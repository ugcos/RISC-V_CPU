`timescale 1ns/1ps
// V5 board top (H-A + H-B NPU). Reset / DDR instance / LED / key handling follow the
// V4.1 board top; I_ips_ddr_top stays at the FPGA top so the verified FDC and
// RCF hierarchy are unchanged. No MNIST model, no boot ROM.
// DDR is reached through the 256-bit wide DMA (v5_wdma) directly on HMIC_S.
// UART: 8N1 RX+TX in core_clk, host protocol in v5_host_link.
// KEY0: DDR self test (write 1 MiB pattern at 0x0100_0000, read back, verify) when ENABLE_BENCH=1.
// KEY1: restore the default baud divider and clear link/DMA error flags.
// LED7 DDR diag, LED6 DMA/link fault, LED5 heartbeat, LED4 CPD, LED3 PLL,
// LED2 init_done, LED1 last self test / bench passed, LED0 activity.
module npu_v5_uart_top #(
    parameter POR_CYCLES=270000, parameter DEBOUNCE_CYCLES=937500,
    parameter BLINK_CYCLES=46875000, parameter LED_ACTIVE_LOW=0,
    parameter UART_DIV=102,                 // 93.75 MHz / 102 = 919,118 baud
    parameter MAX_BURST=16, parameter MAX_OUT=4,
    parameter SELFTEST_LINES=32768,         // 1 MiB
    parameter [24:0] RX_TIMEOUT=25'd18750000,
    parameter ENABLE_NPU=1,
    // DDR bandwidth bench + KEY0 self test (H-A). 0 in the delivery build (measured with the H-B bitstream)
    parameter ENABLE_BENCH=0
) (
    input wire free_clk, ref_clk_p, ref_clk_n, key0_n, key1_n,
    input wire uart_rx,
    output wire [7:0] led, output wire uart_tx,
    output wire mem_cs_n, mem_rst_n, mem_ck, mem_ck_n, mem_cke,
    output wire mem_ras_n, mem_cas_n, mem_we_n, mem_odt,
    output wire [14:0] mem_a, output wire [2:0] mem_ba,
    inout wire [3:0] mem_dqs, mem_dqs_n,
    inout wire [31:0] mem_dq, output wire [3:0] mem_dm
`ifdef V5_SOC
    // SoC build only: second register-bus master (v5_soc_bridge NPU side), granted while the UART link is idle
    , output wire soc_clk, output wire soc_rst_n,
    input wire soc_req, input wire soc_we, input wire [15:0] soc_addr, input wire [31:0] soc_wdata,
    output wire soc_gnt, output wire soc_done, output wire [31:0] soc_rdata,
    // cpu_enable (SoC_interface.md section 6): one-cycle pulse when the HOST (UART link, not the bridge)
    // writes MBOX_GO 0x120 with bit 31 set; soc_mem_ready = DDR initialised. Both in the core_clk domain.
    output wire soc_cpu_enable, output wire soc_mem_ready
`endif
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
    v5_uart_rx urx(.clk(core_clk),.rst_n(rst_n),.div(baud_div),.rx(uart_rx),
        .valid(rx_v),.data(rx_d),.frame_err(rx_ferr));
    v5_uart_tx utx(.clk(core_clk),.rst_n(rst_n),.div(baud_div),
        .valid(tx_v),.ready(tx_rdy),.data(tx_d),.tx(uart_tx));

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
`ifdef V5_SOC
    // Two-cycle bridge access, started only while link_idle: cycle 1 (soc_gnt) address + write/read strobe,
    // cycle 2 (soc_done) address held, read data valid (the perf table is a synchronous-read RAM, like the
    // link's S_REG/S_REG2). The link strobes reg_we/reg_re only after a full request header (link_idle=0
    // for many cycles first), so the two never overlap.
    wire lk_we, lk_re; wire [15:0] lk_addr; wire [31:0] lk_wdata;
    reg [31:0] mbox_go, mbox_st;                  // 0x120 host->CPU word, 0x124 CPU->host word
    reg soc_hold;
    assign soc_gnt=soc_req&&link_idle&&!soc_hold, soc_done=soc_hold;
    always @(posedge core_clk or negedge rst_n) if(!rst_n) soc_hold<=0; else soc_hold<=soc_gnt;
    wire soc_sel=soc_gnt||soc_hold;
    assign reg_we=soc_sel?(soc_gnt&&soc_we):lk_we;  assign reg_re=soc_sel?(soc_gnt&&!soc_we):lk_re;
    assign reg_addr=soc_sel?soc_addr:lk_addr;       assign reg_wdata=soc_sel?soc_wdata:lk_wdata;
    assign soc_rdata=reg_rdata, soc_clk=core_clk, soc_rst_n=rst_n;
    assign soc_cpu_enable=reg_we && reg_addr==16'h0120 && !soc_gnt && reg_wdata[31];
    assign soc_mem_ready=memory_ready;
`endif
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
        .rx_valid(rx_v),.rx_data(rx_d),.rx_ferr(rx_ferr),
        .tx_valid(tx_v),.tx_ready(tx_rdy),.tx_data(tx_d),.link_idle(link_idle),
        .ddr_ready(memory_ready),.ddr_busy(bench_busy||selftest!=0||npu_busy||npu_start),
`ifdef V5_SOC
        .reg_we(lk_we),.reg_re(lk_re),.reg_addr(lk_addr),.reg_wdata(lk_wdata),.reg_rdata(reg_rdata),
`else
        .reg_we(reg_we),.reg_re(reg_re),.reg_addr(reg_addr),.reg_wdata(reg_wdata),.reg_rdata(reg_rdata),
`endif
        .own(h_own),
        .rd_cmd_valid(h_rcv),.rd_cmd_ready(m_rcr&&h_own),.rd_cmd_addr(h_rca),.rd_cmd_lines(h_rcl),
        .rd_valid(m_rv&&h_own),.rd_data(m_rd),.rd_ready(h_rr),.rd_idle(m_ridle),
        .wr_cmd_valid(h_wcv),.wr_cmd_ready(m_wcr&&h_own),.wr_cmd_addr(h_wca),.wr_cmd_lines(h_wcl),
        .wr_valid(h_wv),.wr_ready(m_wr&&h_own),.wr_data(h_wd),.wr_strb(h_ws),
        .wr_idle(m_widle),.dma_err(rd_err||wr_err),.dma_clear(h_clear),
        .st_ok(st_ok),.st_crc(st_crc),.st_drop(st_drop),.st_ferr(st_ferr),.st_tmo(st_tmo));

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
`ifdef V5_SOC
            16'h0120: reg_rdata=mbox_go;
            16'h0124: reg_rdata=mbox_st;
`endif
            default:  reg_rdata=(reg_addr>=16'h1000 && reg_addr<16'h9000) ? perf_rdata : 32'hDEADBEEF;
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
`ifdef V5_SOC
            mbox_go<=0; mbox_st<=0;
`endif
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
`ifdef V5_SOC
                16'h0120: mbox_go<=reg_wdata;
                16'h0124: mbox_st<=reg_wdata;
`endif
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
