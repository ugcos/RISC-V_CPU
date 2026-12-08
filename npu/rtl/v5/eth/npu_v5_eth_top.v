`timescale 1ns/1ps
// V5 A-version top: NPU + Ethernet/UDP front end (no CPU). Derived from npu_v5_uart_top.v (commit 6636209)
// with the V5_SOC branches removed; the UART link stays available. Original header follows.
// V5 board top (H-A + H-B NPU). Reset / DDR instance / LED / key handling follow the
// V4.1 board top; I_ips_ddr_top stays at the FPGA top so the verified FDC and
// RCF hierarchy are unchanged. No MNIST model, no boot ROM.
// DDR is reached through the 256-bit wide DMA (v5_wdma) directly on HMIC_S.
// UART: 8N1 RX+TX in core_clk, host protocol in v5_host_link.
// KEY0: DDR self test (write 1 MiB pattern at 0x0100_0000, read back, verify) when ENABLE_BENCH=1.
// KEY1: restore the default baud divider and clear link/DMA error flags.
// LED7 DDR diag, LED6 DMA/link fault, LED5 heartbeat, LED4 CPD, LED3 PLL,
// LED2 init_done, LED1 last self test / bench passed, LED0 activity.
module npu_v5_eth_top #(
    parameter POR_CYCLES=270000, parameter DEBOUNCE_CYCLES=937500,
    parameter BLINK_CYCLES=46875000, parameter LED_ACTIVE_LOW=0,
    parameter UART_DIV=102,                 // 93.75 MHz / 102 = 919,118 baud
    parameter MAX_BURST=16, parameter MAX_OUT=4,
    parameter SELFTEST_LINES=32768,         // 1 MiB
    parameter [24:0] RX_TIMEOUT=25'd18750000,
    parameter ENABLE_NPU=1,
    // DDR bandwidth bench + KEY0 self test (H-A). 0 in the delivery build (measured with the H-B bitstream)
    parameter ENABLE_BENCH=0,
    // Ethernet (A version): static addressing, the PC keeps a static ARP entry
    parameter [47:0] LOCAL_MAC=48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP=32'hC0A8010B,   // 192.168.1.11
    parameter [15:0] LOCAL_PORT=16'd5005,
    // RTL8211F PHYRSTB low time after configuration, in free_clk (27 MHz) cycles: 20 ms (datasheet minimum 10 ms)
    parameter PHY_RST_CYCLES=540000
) (
    input wire free_clk, ref_clk_p, ref_clk_n, key0_n, key1_n,
    input wire uart_rx,
    output wire [7:0] led, output wire uart_tx,
    output wire mem_cs_n, mem_rst_n, mem_ck, mem_ck_n, mem_cke,
    output wire mem_ras_n, mem_cas_n, mem_we_n, mem_odt,
    output wire [14:0] mem_a, output wire [2:0] mem_ba,
    inout wire [3:0] mem_dqs, mem_dqs_n,
    inout wire [31:0] mem_dq, output wire [3:0] mem_dm,
    // RGMII to the RTL8211F (pins in pds_eth/pins_eth_rgmii.fdc)
    input wire rgmii_rxc, input wire rgmii_rx_ctl, input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, output wire rgmii_tx_ctl, output wire [3:0] rgmii_txd, output wire phy_rstn
);
    localparam LEN_W=24;
    wire por_ready;
    wire ref_clk, core_clk, pll_lock, cpd_lock, init_done, init_fail, align_error;
    wire [5:0] dbg_tran_err_rst_cnt;
    wire [33:0] debug_calib_ctrl;
    wire [87:0] dbg_slice_state;
    reg [1:0] reset_sync=0, ready_sync=0;
    wire rst_n=reset_sync[1];
    wire memory_ready=ready_sync[1];
    reg ddr_diag=0;
    v21_board_reset #(.POR_CYCLES(POR_CYCLES),.LOCK_LOSS_RESET(0)) reset_control(
        .free_clk(free_clk),.pll_lock(pll_lock),.ddr_reset_n(por_ready));
    // PHY hardware reset: one pulse after configuration, timed by free_clk only. It no longer follows the
    // RGMII RX PLL lock (which is clocked by the PHY's own RXC); RX PLL lock loss resets only the FPGA
    // Ethernet logic inside v5_eth_front.
    localparam PHY_RST_W=(PHY_RST_CYCLES<=1)?1:$clog2(PHY_RST_CYCLES);
    reg [PHY_RST_W-1:0] phy_rst_count=0;
    reg phy_rstn_r=1'b0;
    always @(posedge free_clk)
        if(!phy_rstn_r) begin
            if(PHY_RST_CYCLES<=1 || phy_rst_count>=PHY_RST_CYCLES-1) phy_rstn_r<=1'b1;
            else phy_rst_count<=phy_rst_count+1'b1;
        end
    assign phy_rstn=phy_rstn_r;
    always @(posedge core_clk or negedge por_ready) begin
        if(!por_ready) begin reset_sync<=0; ready_sync<=0; ddr_diag<=0; end
        else begin
            reset_sync<={reset_sync[0],1'b1};
            ready_sync<={ready_sync[0],init_done};
            if(init_fail||align_error) ddr_diag<=1'b1;
        end
    end
    GTP_INBUFDS refclk_inbuf(.O(ref_clk),.I(ref_clk_p),.IB(ref_clk_n));

    // ---------------- keys, heartbeat ----------------
    localparam DB_W=(DEBOUNCE_CYCLES<=1)?1:$clog2(DEBOUNCE_CYCLES);
    localparam BL_W=(BLINK_CYCLES<=1)?1:$clog2(BLINK_CYCLES);
    reg [1:0] k0s, k1s; reg k0n, k1n; reg [DB_W-1:0] k0c, k1c;
    reg key0_pulse, key1_pulse, blink; reg [BL_W-1:0] blink_count;
    always @(posedge core_clk or negedge rst_n) begin
        if(!rst_n) begin
            k0s<=2'b11; k1s<=2'b11; k0n<=1; k1n<=1; k0c<=0; k1c<=0;
            key0_pulse<=0; key1_pulse<=0; blink<=0; blink_count<=0;
        end else begin
            k0s<={k0s[0],key0_n}; k1s<={k1s[0],key1_n};
            key0_pulse<=0; key1_pulse<=0;
            if(k0s[1]==k0n) k0c<=0;
            else if(DEBOUNCE_CYCLES<=1||k0c>=DEBOUNCE_CYCLES-1) begin
                k0n<=k0s[1]; k0c<=0; if(!k0s[1]) key0_pulse<=1;
            end else k0c<=k0c+1'b1;
            if(k1s[1]==k1n) k1c<=0;
            else if(DEBOUNCE_CYCLES<=1||k1c>=DEBOUNCE_CYCLES-1) begin
                k1n<=k1s[1]; k1c<=0; if(!k1s[1]) key1_pulse<=1;
            end else k1c<=k1c+1'b1;
            if(BLINK_CYCLES<=1||blink_count>=BLINK_CYCLES-1) begin blink_count<=0; blink<=!blink; end
            else blink_count<=blink_count+1'b1;
        end
    end

    // ---------------- UART ----------------
    reg [15:0] baud_div, baud_next; reg baud_pend;
    wire rx_v, rx_ferr; wire [7:0] rx_d;
    wire tx_v, tx_rdy; wire [7:0] tx_d;
    reg sel_udp, feeding, resp_seen;         // Ethernet select (see the Ethernet front end section)
    wire l_rx_v, l_tx_rdy; wire [7:0] l_rx_d;
    v5_uart_rx urx(.clk(core_clk),.rst_n(rst_n),.div(baud_div),.rx(uart_rx),
        .valid(rx_v),.data(rx_d),.frame_err(rx_ferr));
    v5_uart_tx utx(.clk(core_clk),.rst_n(rst_n),.div(baud_div),
        .valid(tx_v&&!sel_udp),.ready(tx_rdy),.data(tx_d),.tx(uart_tx));

    // ---------------- DMA + users ----------------
    wire [31:0] d_araddr, d_awaddr;
    wire [7:0] d_arlen, d_awlen, d_arid, d_awid, d_rid, d_bid;
    wire [2:0] d_arsize, d_awsize; wire [1:0] d_arburst, d_awburst;
    wire d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire [255:0] d_rdata, d_wdata; wire [31:0] d_wstrb; wire [1:0] d_rresp, d_bresp;
    assign d_arid=8'd0, d_awid=8'd0;

    reg [8:0] cfg_burst; reg [3:0] cfg_out;
    wire rd_err, wr_err;
    wire [31:0] stat_ar, stat_aw; wire [15:0] rlat_min, rlat_max;
    // muxed DMA ports
    wire m_rcv, m_rcr, m_rv, m_rr, m_ridle, m_wcv, m_wcr, m_wv, m_wr, m_widle;
    wire [31:0] m_rca, m_wca; wire [LEN_W-1:0] m_rcl, m_wcl;
    wire [255:0] m_rd, m_wd; wire [31:0] m_ws;
    // host link
    wire h_own, h_rcv, h_rr, h_wcv, h_wv, h_clear;
    wire [31:0] h_rca, h_wca; wire [LEN_W-1:0] h_rcl, h_wcl;
    wire [255:0] h_wd; wire [31:0] h_ws;
    // bench
    wire b_rcv, b_rr, b_wcv, b_wv;
    wire [31:0] b_rca, b_wca; wire [LEN_W-1:0] b_rcl, b_wcl;
    wire [255:0] b_wd; wire [31:0] b_ws;
    wire bench_busy, bench_done;
    wire [31:0] bench_cycles, bench_err, bench_rd, bench_wr;
    // npu
    reg npu_start; reg [31:0] npu_desc; reg [15:0] npu_first, npu_stop; reg npu_done_s;
    wire n_own, n_rcv, n_rr, n_wcv, n_wv, npu_busy, npu_done;
    wire [31:0] n_rca, n_wca, n_ws, npu_cycles, perf_rdata; wire [LEN_W-1:0] n_rcl, n_wcl; wire [255:0] n_wd;
    wire [7:0] npu_err; wire [15:0] npu_layer;
    // DMA owner: host link, NPU or bench (mutually exclusive by start interlocks)
    assign m_rcv=h_own?h_rcv:n_own?n_rcv:b_rcv;  assign m_rca=h_own?h_rca:n_own?n_rca:b_rca;
    assign m_rcl=h_own?h_rcl:n_own?n_rcl:b_rcl;  assign m_rr =h_own?h_rr :n_own?n_rr :b_rr;
    assign m_wcv=h_own?h_wcv:n_own?n_wcv:b_wcv;  assign m_wca=h_own?h_wca:n_own?n_wca:b_wca;
    assign m_wcl=h_own?h_wcl:n_own?n_wcl:b_wcl;  assign m_wv =h_own?h_wv :n_own?n_wv :b_wv;
    assign m_wd =h_own?h_wd :n_own?n_wd :b_wd;   assign m_ws =h_own?h_ws :n_own?n_ws :b_ws;
    reg clear_err_r;
    v5_wdma #(.MAX_BURST(MAX_BURST),.MAX_OUT(MAX_OUT),.LEN_W(LEN_W)) wdma(
        .clk(core_clk),.rst_n(rst_n),.cfg_burst(cfg_burst),.cfg_out(cfg_out),
        .clear_err(h_clear||clear_err_r),.rd_err(rd_err),.wr_err(wr_err),
        .rd_cmd_valid(m_rcv),.rd_cmd_ready(m_rcr),.rd_cmd_addr(m_rca),.rd_cmd_lines(m_rcl),
        .rd_valid(m_rv),.rd_data(m_rd),.rd_ready(m_rr),.rd_idle(m_ridle),
        .wr_cmd_valid(m_wcv),.wr_cmd_ready(m_wcr),.wr_cmd_addr(m_wca),.wr_cmd_lines(m_wcl),
        .wr_valid(m_wv),.wr_ready(m_wr),.wr_data(m_wd),.wr_strb(m_ws),.wr_idle(m_widle),
        .stat_ar(stat_ar),.stat_aw(stat_aw),.stat_rlat_min(rlat_min),.stat_rlat_max(rlat_max),
        .stat_clear(clear_err_r),
        .m_axi_araddr(d_araddr),.m_axi_arlen(d_arlen),.m_axi_arsize(d_arsize),.m_axi_arburst(d_arburst),
        .m_axi_arvalid(d_arvalid),.m_axi_arready(d_arready),.m_axi_rdata(d_rdata),.m_axi_rresp(d_rresp),
        .m_axi_rlast(d_rlast),.m_axi_rvalid(d_rvalid),.m_axi_rready(d_rready),
        .m_axi_awaddr(d_awaddr),.m_axi_awlen(d_awlen),.m_axi_awsize(d_awsize),.m_axi_awburst(d_awburst),
        .m_axi_awvalid(d_awvalid),.m_axi_awready(d_awready),.m_axi_wdata(d_wdata),.m_axi_wstrb(d_wstrb),
        .m_axi_wlast(d_wlast),.m_axi_wvalid(d_wvalid),.m_axi_wready(d_wready),
        .m_axi_bresp(d_bresp),.m_axi_bvalid(d_bvalid),.m_axi_bready(d_bready));

    // registers
    wire link_idle; wire reg_we, reg_re; wire [15:0] reg_addr; wire [31:0] reg_wdata;
    reg [31:0] reg_rdata;
    wire [15:0] st_ok, st_crc, st_drop, st_ferr, st_tmo;
    reg [2:0] b_mode; reg [31:0] b_base_a, b_base_b, b_stride, b_seed, scratch;
    reg [LEN_W-1:0] b_chunk; reg [23:0] b_count;
    reg bench_start; reg [63:0] cyc; reg [31:0] cyc_hi_l;
    reg st_pass;                              // LED1
    reg [1:0] selftest;                       // 0 idle, 1 write, 2 read
    wire [2:0] eff_mode=(selftest==1)?3'd0:((selftest==2)?3'd1:b_mode);
    wire [31:0] eff_base=(selftest!=0)?32'h01000000:b_base_a;
    wire [LEN_W-1:0] eff_chunk=(selftest!=0)?SELFTEST_LINES:b_chunk;
    wire [23:0] eff_count=(selftest!=0)?24'd1:b_count;
    wire [31:0] eff_seed=(selftest!=0)?32'h5eed0001:b_seed;
    generate if(ENABLE_BENCH) begin: bench_g
        v5_ddr_bench #(.LEN_W(LEN_W)) bench(.clk(core_clk),.rst_n(rst_n),
            .start(bench_start),.mode(eff_mode),.base_a(eff_base),.base_b(b_base_b),
            .chunk_lines(eff_chunk),.stride_bytes(b_stride),.count(eff_count),.seed(eff_seed),
            .busy(bench_busy),.done(bench_done),.cycles(bench_cycles),.err_lines(bench_err),
            .rd_lines(bench_rd),.wr_lines(bench_wr),
            .rd_cmd_valid(b_rcv),.rd_cmd_ready(m_rcr&&!h_own&&!n_own),.rd_cmd_addr(b_rca),.rd_cmd_lines(b_rcl),
            .rd_valid(m_rv&&!h_own&&!n_own),.rd_data(m_rd),.rd_ready(b_rr),.rd_idle(m_ridle),
            .wr_cmd_valid(b_wcv),.wr_cmd_ready(m_wcr&&!h_own&&!n_own),.wr_cmd_addr(b_wca),.wr_cmd_lines(b_wcl),
            .wr_valid(b_wv),.wr_ready(m_wr&&!h_own&&!n_own),.wr_data(b_wd),.wr_strb(b_ws),.wr_idle(m_widle));
    end else begin: no_bench
        assign bench_busy=0, bench_done=0, bench_cycles=0, bench_err=0, bench_rd=0, bench_wr=0;
        assign b_rcv=0, b_rca=0, b_rcl=0, b_rr=0, b_wcv=0, b_wca=0, b_wcl=0, b_wv=0, b_wd=0, b_ws=0;
    end endgenerate
    v5_host_link #(.LEN_W(LEN_W),.RX_TIMEOUT(RX_TIMEOUT)) link(.clk(core_clk),.rst_n(rst_n),
        .rx_valid(l_rx_v),.rx_data(l_rx_d),.rx_ferr(rx_ferr&&!sel_udp),
        .tx_valid(tx_v),.tx_ready(l_tx_rdy),.tx_data(tx_d),.link_idle(link_idle),
        .ddr_ready(memory_ready),.ddr_busy(bench_busy||selftest!=0||npu_busy||npu_start),
        .reg_we(reg_we),.reg_re(reg_re),.reg_addr(reg_addr),.reg_wdata(reg_wdata),.reg_rdata(reg_rdata),
        .own(h_own),
        .rd_cmd_valid(h_rcv),.rd_cmd_ready(m_rcr&&h_own),.rd_cmd_addr(h_rca),.rd_cmd_lines(h_rcl),
        .rd_valid(m_rv&&h_own),.rd_data(m_rd),.rd_ready(h_rr),.rd_idle(m_ridle),
        .wr_cmd_valid(h_wcv),.wr_cmd_ready(m_wcr&&h_own),.wr_cmd_addr(h_wca),.wr_cmd_lines(h_wcl),
        .wr_valid(h_wv),.wr_ready(m_wr&&h_own),.wr_data(h_wd),.wr_strb(h_ws),
        .wr_idle(m_widle),.dma_err(rd_err||wr_err),.dma_clear(h_clear),
        .st_ok(st_ok),.st_crc(st_crc),.st_drop(st_drop),.st_ferr(st_ferr),.st_tmo(st_tmo));


    // ---------------- Ethernet front end (A version) ----------------
    // One UDP datagram = one v5proto request. A datagram is fed to the link only while the link is idle,
    // at up to one byte per clock until its last byte (the link accepts a byte every clock while
    // receiving), and the response goes back as one datagram (tx_end when the link is idle again).
    // UART bytes arriving while a UDP request/response is in progress are ignored.
    wire e_rx_valid, e_rx_last, e_tx_full; wire [7:0] e_rx_data; wire [31:0] eth_status;
    wire [511:0] eth_rx_diag;
    wire [31:0] eth_snap_seq; wire [127:0] eth_snap;
    wire [31:0] eth_cap_status, eth_cap_generation, eth_cap_data;
    wire [191:0] eth_cap_record;
    wire eth_core_rst_n;
    wire e_pop=feeding&&e_rx_valid;
    assign l_rx_v=sel_udp ? e_pop : rx_v;
    assign l_rx_d=sel_udp ? e_rx_data : rx_d;
    assign l_tx_rdy=sel_udp ? !e_tx_full : tx_rdy;
    wire e_tx_we=sel_udp&&tx_v&&!e_tx_full;
    wire e_tx_end=sel_udp&&!feeding&&link_idle&&resp_seen;
    always @(posedge core_clk or negedge rst_n) begin
        if(!rst_n) begin sel_udp<=0; feeding<=0; resp_seen<=0; end
        else begin
            if(!sel_udp) begin
                if(link_idle&&e_rx_valid&&!rx_v) begin sel_udp<=1; feeding<=1; resp_seen<=0; end
            end else begin
                if(e_pop&&e_rx_last) feeding<=0;
                if(e_tx_we) resp_seen<=1;
                if(!feeding&&link_idle) begin sel_udp<=0; resp_seen<=0; end   // response sent (or none)
            end
            // Ethernet reset emptied the RX FIFO: the rest of a datagram being fed is gone. The link then
            // times out the partial request and goes idle, which releases sel_udp above.
            if(!eth_core_rst_n) feeding<=0;
        end
    end
    v5_eth_front #(.LOCAL_MAC(LOCAL_MAC),.LOCAL_IP(LOCAL_IP),.LOCAL_PORT(LOCAL_PORT)) eth(
        .rgmii_rxc(rgmii_rxc),.rgmii_rx_ctl(rgmii_rx_ctl),.rgmii_rxd(rgmii_rxd),
        .rgmii_txc(rgmii_txc),.rgmii_tx_ctl(rgmii_tx_ctl),.rgmii_txd(rgmii_txd),.phy_rstn(),.pll_rst(1'b0),
        .clk(core_clk),.rst_n(rst_n),.rx_valid(e_rx_valid),.rx_data(e_rx_data),.rx_last(e_rx_last),.rx_re(e_pop),
        .tx_we(e_tx_we),.tx_wd(tx_d),.tx_end(e_tx_end),.tx_full(e_tx_full),.status(eth_status),.rx_diag(eth_rx_diag),
        .diag_snap_re(reg_re&&(reg_addr==16'h0180)),.diag_snap_seq(eth_snap_seq),.diag_snap(eth_snap),
        .capture_arm_re(reg_re&&(reg_addr==16'h0198)),.capture_raddr(reg_addr[10:2]),
        .capture_status(eth_cap_status),.capture_generation(eth_cap_generation),
        .capture_record(eth_cap_record),.capture_rdata(eth_cap_data),.eth_core_rst_n(eth_core_rst_n));

    // NPU control (0x100..), per-layer perf table (0x1000 + (layer*8+word)*4)
    // npu_start/npu_desc/... are declared with the DMA wiring (used by the host link)
    generate if(ENABLE_NPU) begin: npu_g
        v5_npu #(.P(8),.LEN_W(LEN_W)) npu(.clk(core_clk),.rst_n(rst_n),
            .start(npu_start),.desc_base(npu_desc),.first_layer(npu_first),.stop_after(npu_stop),
            .busy(npu_busy),.done(npu_done),.error(npu_err),.cur_layer(npu_layer),.run_cycles(npu_cycles),
            .perf_raddr(reg_addr[14:2]-13'h400),.perf_rdata(perf_rdata),.own(n_own),
            .rd_cmd_valid(n_rcv),.rd_cmd_ready(m_rcr&&n_own&&!h_own),.rd_cmd_addr(n_rca),.rd_cmd_lines(n_rcl),
            .rd_valid(m_rv&&n_own&&!h_own),.rd_data(m_rd),.rd_ready(n_rr),.rd_idle(m_ridle),
            .wr_cmd_valid(n_wcv),.wr_cmd_ready(m_wcr&&n_own&&!h_own),.wr_cmd_addr(n_wca),.wr_cmd_lines(n_wcl),
            .wr_valid(n_wv),.wr_ready(m_wr&&n_own&&!h_own),.wr_data(n_wd),.wr_strb(n_ws),
            .wr_idle(m_widle),.dma_err(rd_err||wr_err));
    end else begin: no_npu
        assign n_own=0, n_rcv=0, n_rr=0, n_wcv=0, n_wv=0, npu_busy=0, npu_done=0;
        assign n_rca=0, n_wca=0, n_ws=0, npu_cycles=0, perf_rdata=0, n_rcl=0, n_wcl=0, n_wd=0, npu_err=0, npu_layer=0;
    end endgenerate
    localparam [7:0] MB8=MAX_BURST, MO8=MAX_OUT;
    localparam [31:0] BUILD={8'd8,8'd0,MB8,MO8};
    always @* begin
        case(reg_addr)
            16'h0000: reg_rdata=32'h56354841;
            16'h0004: reg_rdata=BUILD;
            16'h0008: reg_rdata={22'd0,ddr_diag,cpd_lock,pll_lock,st_pass,bench_done,bench_busy,
                                 wr_err,rd_err,(selftest!=0),memory_ready};
            16'h000C: reg_rdata={16'd0,baud_div};
            16'h0010: reg_rdata=cyc[31:0];
            16'h0014: reg_rdata=cyc_hi_l;
            16'h0018: reg_rdata={12'd0,cfg_out,7'd0,cfg_burst};
            16'h001C: reg_rdata={st_crc,st_ok};
            16'h0020: reg_rdata={st_ferr,st_drop};
            16'h0024: reg_rdata={16'd0,st_tmo};
            16'h0028: reg_rdata=stat_ar;
            16'h002C: reg_rdata=stat_aw;
            16'h0030: reg_rdata={rlat_max,rlat_min};
            16'h0040: reg_rdata={29'd0,b_mode};
            16'h0048: reg_rdata=b_base_a;
            16'h004C: reg_rdata=b_base_b;
            16'h0050: reg_rdata={{(32-LEN_W){1'b0}},b_chunk};
            16'h0054: reg_rdata=b_stride;
            16'h0058: reg_rdata={8'd0,b_count};
            16'h005C: reg_rdata=b_seed;
            16'h0060: reg_rdata={30'd0,bench_done,bench_busy};
            16'h0064: reg_rdata=bench_cycles;
            16'h0068: reg_rdata=bench_err;
            16'h006C: reg_rdata=bench_rd;
            16'h0070: reg_rdata=bench_wr;
            16'h0080: reg_rdata=scratch;
            16'h0104: reg_rdata=npu_desc;
            16'h0108: reg_rdata={16'd0,npu_first};
            16'h010C: reg_rdata={16'd0,npu_stop};
            16'h0110: reg_rdata={16'd0,npu_err,6'd0,npu_done_s,npu_busy};
            16'h0114: reg_rdata={16'd0,npu_layer};
            16'h0118: reg_rdata=npu_cycles;
            16'h0130: reg_rdata=eth_status;           // {n_good[11:0],n_drop[11:0],n_sent[5:0],underrun,locked}
            16'h0134: reg_rdata=eth_rx_diag[31:0];    // CRC (after higher priority causes)
            16'h0138: reg_rdata=eth_rx_diag[63:32];   // header / filter
            16'h013C: reg_rdata=eth_rx_diag[95:64];   // RX_ER during S_FRAME
            16'h0140: reg_rdata=eth_rx_diag[127:96];  // UDP length / short frame
            16'h0144: reg_rdata=eth_rx_diag[159:128]; // RX payload FIFO full
            16'h0148: reg_rdata=eth_rx_diag[191:160]; // otherwise unclassified n_drop
            16'h014C: reg_rdata=eth_rx_diag[223:192]; // preamble rejects (outside n_drop)
            16'h0150: reg_rdata=32'h52584431;         // "RXD1" diagnostic map identifier
            16'h0154: reg_rdata=32'h52584432;         // "RXD2" extension; RXD1 remains unchanged
            16'h0158: reg_rdata=eth_rx_diag[255:224]; // CRC residue failures, independent of all filters
            16'h015C: reg_rdata=eth_rx_diag[287:256]; // destination MAC failures
            16'h0160: reg_rdata=eth_rx_diag[319:288]; // EtherType failures
            16'h0164: reg_rdata=eth_rx_diag[351:320]; // IPv4 version failures
            16'h0168: reg_rdata=eth_rx_diag[383:352]; // IPv4 IHL failures
            16'h016C: reg_rdata=eth_rx_diag[415:384]; // fragmentation failures
            16'h0170: reg_rdata=eth_rx_diag[447:416]; // IP protocol failures
            16'h0174: reg_rdata=eth_rx_diag[479:448]; // destination IP failures
            16'h0178: reg_rdata=eth_rx_diag[511:480]; // destination UDP port failures
            16'h0180: reg_rdata=eth_snap_seq;        // read freezes the associated four words
            16'h0184: reg_rdata=eth_snap[31:0];      // field mask + CRC/RX_ER/FIFO/length/good flags
            16'h0188: reg_rdata=eth_snap[63:32];     // valid, byte offset, actual, expected, field ID
            16'h018C: reg_rdata=eth_snap[95:64];     // received frame CRC residue
            16'h0190: reg_rdata=eth_snap[127:96];    // {5'd0,frame_bytes[10:0],udp_length[15:0]}
            16'h0194: reg_rdata=32'h52584433;         // RXD3; existing RXD1/RXD2 IDs unchanged
            16'h0198: reg_rdata=eth_cap_generation;  // read arms next frame unless busy/not ready
            16'h019C: reg_rdata=eth_cap_status;      // bit0 valid, bit1 busy, bit2 ready
            16'h01A0: reg_rdata=eth_cap_generation;  // side-effect-free generation, modulo 2^32
            16'h01A4: reg_rdata=eth_cap_record[31:0];    // captured frame sequence
            16'h01A8: reg_rdata=eth_cap_record[63:32];   // captured frame flags
            16'h01AC: reg_rdata=eth_cap_record[95:64];   // captured first mismatch
            16'h01B0: reg_rdata=eth_cap_record[127:96];  // captured full-frame CRC residue
            16'h01B4: reg_rdata=eth_cap_record[159:128]; // captured frame/UDP lengths
            16'h01B8: reg_rdata=eth_cap_record[191:160]; // count[11:0], truncated[12], n-saturated[13]
            default:  reg_rdata=(reg_addr>=16'h0800 && reg_addr<16'h1000 && reg_addr[1:0]==0) ? eth_cap_data :
                               (reg_addr>=16'h1000 && reg_addr<16'h9000) ? perf_rdata : 32'hDEADBEEF;
        endcase
    end
    always @(posedge core_clk or negedge rst_n) begin
        if(!rst_n) begin
            baud_div<=UART_DIV; baud_next<=UART_DIV; baud_pend<=0;
            cfg_burst<=MAX_BURST; cfg_out<=MAX_OUT;
            b_mode<=0; b_base_a<=32'h01000000; b_base_b<=32'h02000000; b_stride<=0; b_seed<=0;
            b_chunk<=0; b_count<=1; scratch<=0; bench_start<=0; cyc<=0; cyc_hi_l<=0;
            st_pass<=0; selftest<=0; clear_err_r<=0;
            npu_start<=0; npu_desc<=32'h00100000; npu_first<=0; npu_stop<=16'hffff; npu_done_s<=0;
        end else begin
            cyc<=cyc+1'b1; bench_start<=0; clear_err_r<=0; npu_start<=0;
            if(npu_done) npu_done_s<=1;
            if(reg_re&&reg_addr==16'h0010) cyc_hi_l<=cyc[63:32];
            if(reg_we) case(reg_addr)
                16'h000C: begin baud_next<=(reg_wdata[15:0]<16'd4)?16'd4:reg_wdata[15:0]; baud_pend<=1; end
                16'h0018: begin cfg_burst<=reg_wdata[8:0]; cfg_out<=reg_wdata[19:16]; end
                16'h0040: b_mode<=reg_wdata[2:0];
                16'h0044: if(!bench_busy&&selftest==0&&!h_own&&!npu_busy) bench_start<=1;
                16'h0048: b_base_a<=reg_wdata;
                16'h004C: b_base_b<=reg_wdata;
                16'h0050: b_chunk<=reg_wdata[LEN_W-1:0];
                16'h0054: b_stride<=reg_wdata;
                16'h0058: b_count<=reg_wdata[23:0];
                16'h005C: b_seed<=reg_wdata;
                16'h0080: scratch<=reg_wdata;
                16'h0084: clear_err_r<=1;
                16'h0100: if(reg_wdata[0]&&!npu_busy&&!bench_busy&&selftest==0&&memory_ready) begin npu_start<=1; npu_done_s<=0; end
                16'h0104: npu_desc<=reg_wdata;
                16'h0108: npu_first<=reg_wdata[15:0];
                16'h010C: npu_stop<=reg_wdata[15:0];
                default: ;
            endcase
            // a new baud rate applies after the current response has left the wire
            if(baud_pend&&link_idle&&tx_rdy&&!tx_v) begin baud_div<=baud_next; baud_pend<=0; end
            if(key1_pulse) begin baud_div<=UART_DIV; baud_pend<=0; clear_err_r<=1; end
            // KEY0 self test: write pass then verify pass
            if(ENABLE_BENCH&&key0_pulse&&selftest==0&&!bench_busy&&!h_own&&!npu_busy&&memory_ready) begin
                selftest<=1; bench_start<=1; st_pass<=0;
            end else if(selftest==1&&bench_done&&!bench_busy&&!bench_start) begin
                selftest<=2; bench_start<=1;
            end else if(selftest==2&&bench_done&&!bench_busy&&!bench_start) begin
                selftest<=0; st_pass<=(bench_err==0)&&(bench_rd==SELFTEST_LINES)&&!rd_err&&!wr_err;
            end
        end
    end

    // activity stretch for LED0
    reg [22:0] act; wire activity=!link_idle||bench_busy||(selftest!=0)||rx_v||npu_busy;
    always @(posedge core_clk or negedge rst_n)
        if(!rst_n) act<=0; else if(activity) act<={23{1'b1}}; else if(act!=0) act<=act-1'b1;
    wire [7:0] logic_led={ddr_diag,(rd_err||wr_err||npu_err!=0),blink,cpd_lock,pll_lock,memory_ready,st_pass,act!=0};
    assign led=LED_ACTIVE_LOW?~logic_led:logic_led;

    ddr3_100pro_v115 I_ips_ddr_top(
        .ref_clk(ref_clk),.resetn(por_ready),.core_clk(core_clk),
        .pll_lock(pll_lock),.phy_pll_lock(),.gpll_lock(),.rst_gpll_lock(),
        .ddrphy_cpd_lock(cpd_lock),.ddr_init_done(init_done),
        .axi_araddr(d_araddr[29:0]),.axi_arlen(d_arlen),.axi_arsize(d_arsize),.axi_arburst(d_arburst),
        .axi_arvalid(d_arvalid),.axi_arready(d_arready),
        .axi_rdata(d_rdata),.axi_rresp(d_rresp),.axi_rlast(d_rlast),.axi_rvalid(d_rvalid),.axi_rready(d_rready),
        .axi_awaddr(d_awaddr[29:0]),.axi_awlen(d_awlen),.axi_awsize(d_awsize),.axi_awburst(d_awburst),
        .axi_awvalid(d_awvalid),.axi_awready(d_awready),
        .axi_wdata(d_wdata),.axi_wstrb(d_wstrb),.axi_wlast(d_wlast),.axi_wvalid(d_wvalid),.axi_wready(d_wready),
        .axi_bresp(d_bresp),.axi_bvalid(d_bvalid),.axi_bready(d_bready),
        .axi_arid(d_arid),.axi_awid(d_awid),.axi_rid(d_rid),.axi_bid(d_bid),
        .apb_clk(1'b0),.apb_rst_n(1'b0),.apb_sel(1'b0),.apb_enable(1'b0),
        .apb_addr(8'd0),.apb_write(1'b0),.apb_wdata(16'd0),.apb_ready(),.apb_rdata(),
        .mem_cs_n(mem_cs_n),.mem_rst_n(mem_rst_n),.mem_ck(mem_ck),.mem_ck_n(mem_ck_n),
        .mem_cke(mem_cke),.mem_ras_n(mem_ras_n),.mem_cas_n(mem_cas_n),
        .mem_we_n(mem_we_n),.mem_odt(mem_odt),.mem_a(mem_a),.mem_ba(mem_ba),
        .mem_dqs(mem_dqs),.mem_dqs_n(mem_dqs_n),.mem_dq(mem_dq),.mem_dm(mem_dm),
        .dbg_gate_start(1'b0),.dbg_cpd_start(1'b0),.dbg_ddrphy_rst_n(1'b1),
        .dbg_gpll_scan_rst(1'b0),.samp_position_dyn_adj(1'b0),
        .init_samp_position_even(32'd0),.init_samp_position_odd(32'd0),
        .wrcal_position_dyn_adj(1'b0),.init_wrcal_position(32'd0),
        .force_read_clk_ctrl(1'b0),.init_slip_step(16'd0),.init_read_clk_ctrl(12'd0),
        .debug_cpd_offset_adj(1'b0),.debug_cpd_offset_dir(1'b0),.debug_cpd_offset(10'd0),
        .ck_dly_en(1'b1),.init_ck_dly_step(8'd0),
        .dbg_ddrphy_init_fail(init_fail),.align_error(align_error),
        .debug_calib_ctrl(debug_calib_ctrl),.dbg_slice_status(),.dbg_slice_state(dbg_slice_state),.debug_data(),
        .dbg_dll_upd_state(),.debug_gpll_dps_phase(),.dbg_rst_dps_state(),
        .dbg_tran_err_rst_cnt(dbg_tran_err_rst_cnt),.debug_dps_cnt_dir0(),.debug_dps_cnt_dir1(),
        .ck_dly_set_bin(),.debug_rst_state(),.debug_cpd_state()
    );
endmodule
