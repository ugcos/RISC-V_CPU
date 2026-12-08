`timescale 1ns/1ps
// V5 Ethernet front end: RGMII <-> UDP payload byte streams in the NPU core clock (93.75 MHz).
//   RX: v5_rgmii_io -> v5_eth_rx -> 8 KiB commit/rollback FIFO (125 -> core): rx_valid/rx_data/rx_last/rx_re (FWFT);
//       rx_last marks the last byte of a datagram
//   TX: tx_we/tx_wd bytes + tx_end (core) -> 2 KiB commit FIFO + length FIFO (core -> 125) -> v5_eth_tx
// One UDP datagram carries one v5proto request / response. tx_end closes the current response; its length
// is counted here. No ARP/ICMP/DHCP: the PC uses a static ARP entry; replies go to the last good sender.
module v5_eth_front #(parameter [47:0] LOCAL_MAC=48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP=32'hC0A8010B,
                      parameter [15:0] LOCAL_PORT=16'd5005) (
    input wire rgmii_rxc, input wire rgmii_rx_ctl, input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, output wire rgmii_tx_ctl, output wire [3:0] rgmii_txd, output wire phy_rstn,
    input wire clk, input wire rst_n,                         // NPU core clock domain
    input wire pll_rst,                                       // RX PLL reset (soft reset key); tie 0 when unused
    output wire rx_valid, output wire [7:0] rx_data, output wire rx_last, input wire rx_re,
    input wire tx_we, input wire [7:0] tx_wd, input wire tx_end, output wire tx_full,
    output wire [31:0] status,                                // legacy status, unchanged
    output wire [511:0] rx_diag,                              // old seven + RXD2 nine counters
    input wire diag_snap_re,                                 // read 0x180 freezes a coherent frame record
    output reg [31:0] diag_snap_seq,
    output reg [127:0] diag_snap,
    input wire capture_arm_re, input wire [8:0] capture_raddr,
    output wire eth_core_rst_n,                              // Ethernet (RX PLL) reset seen in the core domain
    output wire [31:0] capture_status, output reg [31:0] capture_generation,
    output reg [191:0] capture_record, output wire [31:0] capture_rdata
);
    wire eclk, locked;
    wire rx_dv, rx_er, tx_en; wire [7:0] rxd, txd;
    v5_rgmii_io phy(.rgmii_rxc(rgmii_rxc),.rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),
        .rgmii_txc(rgmii_txc),.rgmii_tx_ctl(rgmii_tx_ctl),.rgmii_txd(rgmii_txd),.clk(eclk),.locked(locked),.pll_rst(pll_rst),
        .rx_dv(rx_dv),.rx_er(rx_er),.rxd(rxd),.tx_en(tx_en),.txd(txd));
    assign phy_rstn=locked;   // RX PLL lock only; npu_v5_eth_top no longer routes this to the PHY reset pin
    reg [2:0] erst; always @(posedge eclk or negedge locked) if(!locked) erst<=0; else erst<={erst[1:0],1'b1};
    wire erst_n=erst[2];
    // ---------------- RX ----------------
    wire f_we, f_commit, f_abort, f_full; wire [8:0] f_wd;
    wire [47:0] peer_mac; wire [31:0] peer_ip; wire [15:0] peer_port, n_good, n_drop, n_sent; wire peer_valid, underrun;
    wire [511:0] diag_bin;
    wire [159:0] frame_snapshot;
    wire cap_ack;
    wire [191:0] cap_record;
    wire [31:0] cap_ram_data;
    reg cap_req;
    (* syn_preserve=1 *) reg cap_req_s1, cap_req_s2, cap_ack_s1, cap_ack_s2;
    reg cap_busy, cap_valid;
    // Either core reset or RX reset invalidates the capture in BOTH domains.
    // Async assertion and local two-clock release prevent stale ack after reset.
    wire cap_reset_n=rst_n&&erst_n;
    reg [1:0] cap_er, cap_cr;
    always @(posedge eclk or negedge cap_reset_n)
        if(!cap_reset_n) cap_er<=0; else cap_er<={cap_er[0],1'b1};
    always @(posedge clk or negedge cap_reset_n)
        if(!cap_reset_n) cap_cr<=0; else cap_cr<={cap_cr[0],1'b1};
    (* syn_preserve=1 *) reg cap_ready_s1, cap_ready_s2;
    wire cap_ready=cap_cr[1]&&cap_ready_s2;
    // The same reset also clears the core side of all three FIFOs, so both sides of each FIFO restart empty
    // together after an RX PLL lock loss (otherwise the core would read stale RX words and the PHY side
    // would resend stale TX datagrams).
    wire ecore_rst_n=cap_cr[1];
    assign eth_core_rst_n=ecore_rst_n;
    v5_eth_rx #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.LOCAL_PORT(LOCAL_PORT)) mac_rx(.clk(eclk),.rst_n(erst_n),
        .rx_dv(rx_dv),.rx_er(rx_er),.rxd(rxd),.fifo_we(f_we),.fifo_wd(f_wd),.fifo_commit(f_commit),.fifo_abort(f_abort),
        .fifo_full(f_full),.peer_mac(peer_mac),.peer_ip(peer_ip),.peer_port(peer_port),.peer_valid(peer_valid),
        .n_good(n_good),.n_drop(n_drop),
        .drop_crc(diag_bin[31:0]),.drop_header(diag_bin[63:32]),.drop_rx_er(diag_bin[95:64]),
        .drop_length(diag_bin[127:96]),.drop_fifo(diag_bin[159:128]),
        .drop_other(diag_bin[191:160]),.drop_preamble(diag_bin[223:192]),
        .crc_any(diag_bin[255:224]),.field_counts(diag_bin[511:256]),.frame_snapshot(frame_snapshot),
        .capture_rst_n(cap_er[1]),.capture_req(cap_req_s2),.capture_ack(cap_ack),.capture_record(cap_record),
        .capture_rclk(clk),.capture_raddr(capture_raddr),.capture_rdata(cap_ram_data));
    v5_async_fifo #(.W(9),.AW(13),.COMMIT(1)) rxq(.wclk(eclk),.wrst_n(erst_n),.we(f_we),.wd(f_wd),.commit(f_commit),
        .abort(f_abort),.full(f_full),.rclk(clk),.rrst_n(ecore_rst_n),.re(rx_re),.rd({rx_last,rx_data}),.valid(rx_valid),.rlevel());
    // ---------------- TX ----------------
    reg [15:0] tlen;
    wire t_wdo=tx_we&&!tx_full;
    always @(posedge clk or negedge ecore_rst_n)
        if(!ecore_rst_n) tlen<=0; else if(tx_end) tlen<=0; else if(t_wdo) tlen<=tlen+1'b1;
    wire [15:0] end_len=tlen+(t_wdo?16'd1:16'd0);
    wire l_full, l_valid, l_re, d_valid, d_re; wire [15:0] l_data; wire [7:0] d_data; wire [11:0] d_level;
    v5_async_fifo #(.W(8),.AW(11),.COMMIT(1)) txq(.wclk(clk),.wrst_n(ecore_rst_n),.we(tx_we),.wd(tx_wd),
        .commit(tx_end),.abort(1'b0),.full(tx_full),
        .rclk(eclk),.rrst_n(erst_n),.re(d_re),.rd(d_data),.valid(d_valid),.rlevel(d_level));
    v5_async_fifo #(.W(16),.AW(2),.COMMIT(0)) lenq(.wclk(clk),.wrst_n(ecore_rst_n),.we(tx_end&&end_len!=0),.wd(end_len),
        .commit(1'b0),.abort(1'b0),.full(l_full),
        .rclk(eclk),.rrst_n(erst_n),.re(l_re),.rd(l_data),.valid(l_valid),.rlevel());
    v5_eth_tx #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.LOCAL_PORT(LOCAL_PORT)) mac_tx(.clk(eclk),.rst_n(erst_n),
        .len_valid(l_valid),.len_data(l_data),.len_re(l_re),.d_valid(d_valid),.d_data(d_data),.d_re(d_re),.d_level(d_level),
        .peer_mac(peer_mac),.peer_ip(peer_ip),.peer_port(peer_port),.peer_valid(peer_valid),
        .tx_en(tx_en),.txd(txd),.n_sent(n_sent),.underrun(underrun));
    // status: counters from the 125 MHz domain, sampled through two flops (debug only, may be torn)
    reg [31:0] st1, st2;
    always @(posedge clk) begin st1<={n_good[11:0],n_drop[11:0],n_sent[5:0],underrun,locked}; st2<=st1; end
    assign status=st2;
    // Each counter advances by at most one per eclk. Register Gray code in the
    // source domain, synchronize twice, then decode/register in the core domain.
    // Individual words are coherent; sequential UART reads are not an atomic set.
    // RX reset (loss of locked) clears source counts; core reset clears samplers.
    genvar dc;
    generate for(dc=0;dc<16;dc=dc+1) begin: diag_cdc
        reg [31:0] gray;
        (* syn_preserve=1 *) reg [31:0] gray_s1, gray_s2;
        reg [31:0] value;
        function [31:0] g2b; input [31:0] g; integer k; begin
            g2b[31]=g[31]; for(k=30;k>=0;k=k-1) g2b[k]=g2b[k+1]^g[k];
        end endfunction
        always @(posedge eclk or negedge erst_n)
            if(!erst_n) gray<=0;
            else gray<=diag_bin[dc*32+:32]^(diag_bin[dc*32+:32]>>1);
        always @(posedge clk or negedge rst_n)
            if(!rst_n) begin gray_s1<=0; gray_s2<=0; value<=0; end
            else begin gray_s1<=gray; gray_s2<=gray_s1; value<=g2b(gray_s2); end
        assign rx_diag[dc*32+:32]=value;
    end endgenerate
    // Continuous bundled-data mailbox. Source holds the complete record until
    // the core has sampled it and issues the next request. Ack crosses two flops;
    // the 160-bit data is stable before the core consumes that ack.
    reg snap_req, snap_ack;
    (* syn_preserve=1 *) reg req_s1, req_s2, ack_s1, ack_s2;
    reg [159:0] snap_mailbox, snap_live;
    always @(posedge eclk or negedge erst_n) begin
        if(!erst_n) begin req_s1<=0; req_s2<=0; snap_ack<=0; snap_mailbox<=0; end
        else begin
            req_s1<=snap_req; req_s2<=req_s1;
            if(req_s2!=snap_ack) begin snap_mailbox<=frame_snapshot; snap_ack<=req_s2; end
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin snap_req<=0; ack_s1<=0; ack_s2<=0; snap_live<=0; diag_snap<=0; diag_snap_seq<=0; end
        else begin
            ack_s1<=snap_ack; ack_s2<=ack_s1;
            if(ack_s2==snap_req) begin snap_live<=snap_mailbox; snap_req<=!snap_req; end
            if(diag_snap_re) begin diag_snap<=snap_live[159:32]; diag_snap_seq<=snap_live[31:0]; end
        end
    end
    // v5_host_link samples reg_rdata in S_REG2, one clock after reg_re freezes
    // both sequence and words. Every returned word belongs to that same frame.
    // RXD3: one outstanding arm. The RAM and source record stop changing before
    // ack crosses two flops. UART reads are legal only while valid && !busy.
    always @(posedge eclk or negedge cap_er[1]) begin
        if(!cap_er[1]) begin cap_req_s1<=0; cap_req_s2<=0; end
        else begin cap_req_s1<=cap_req; cap_req_s2<=cap_req_s1; end
    end
    always @(posedge clk or negedge cap_cr[1]) begin
        if(!cap_cr[1]) begin
            cap_req<=0; cap_ack_s1<=0; cap_ack_s2<=0; cap_busy<=0; cap_valid<=0;
            cap_ready_s1<=0; cap_ready_s2<=0; capture_generation<=0; capture_record<=0;
        end else begin
            cap_ready_s1<=cap_er[1]; cap_ready_s2<=cap_ready_s1;
            cap_ack_s1<=cap_ack; cap_ack_s2<=cap_ack_s1;
            if(cap_busy&&(cap_ack_s2==cap_req)) begin
                capture_record<=cap_record; cap_busy<=0; cap_valid<=1;
            end
            if(capture_arm_re&&cap_ready&&!cap_busy) begin
                cap_req<=!cap_req; cap_busy<=1; cap_valid<=0;
                capture_generation<=capture_generation+1'b1; capture_record<=0;
            end
        end
    end
    assign capture_status={29'd0,cap_ready,cap_busy,cap_valid};
    genvar rb;
    generate for(rb=0;rb<4;rb=rb+1) begin: capture_read_mask
        localparam [11:0] BYTE_LANE=rb;
        assign capture_rdata[rb*8+:8]=(cap_valid&&!cap_busy&&
            (({1'b0,capture_raddr,2'b00}+BYTE_LANE)<capture_record[171:160])) ? cap_ram_data[rb*8+:8] : 8'd0;
    end endgenerate
endmodule
