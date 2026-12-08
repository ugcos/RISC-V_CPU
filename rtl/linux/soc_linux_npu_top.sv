`timescale 1ns/1ps
// Linux + NPU + Ethernet SoC FPGA top (docs/soc/linux_npu_eth_plan.md, contract C1). One bitstream:
//   - CPU clock domain: soc_linux_domain (Linux I32K, unchanged CPU/caches) with Npu=1: the NPU register window
//     0x4002_0000-0x4002_FFFF goes through the AXI-B1 soc_axil_native + v5_soc_bridge CDC to the register bus below.
//   - core clock domain (DDR IP clock): the NPU section of npu_v5_eth_top.v (phyrst-v2, wt/eth-phyrst 793aa53):
//     v5_npu, v5_wdma, v5_host_link, v5_eth_front and the register bank, with these integration changes only:
//       * the host link is fed by UDP only; the board UART pins belong to the Linux console (no v5_uart_rx/tx);
//       * register bus: second master = CPU bridge, granted while link_idle (AXI-B1 soc_top.v scheme);
//       * NPU DMA window: v5_wdma -> npu_win (HMIC = 0x1000_0000 | addr[27:0]) -> soc_ddr_arbiter S0, so no NPU
//         access can reach the Linux DDR region HMIC 0x0000_0000-0x0FFF_FFFF (CPU 0xC000_0000-0xCFFF_FFFF);
//       * OWNER 0x1C0 (who may start the NPU / use the DMA), INTEG_ID 0x1C4.
//   - one DDR3 controller I_ips_ddr_top (same instance name, FDC/RCF hierarchy as soc_linux_top / npu_v5_eth_top),
//     soc_ddr_arbiter S0 = NPU DMA, S1 = CPU DDR bridge (AXI-B1 ICD section 8).
// KEY0 resets the CPU only (NPU state, DDR contents and model parameters are kept; OWNER returns to HOST).
// KEY1 clears the NPU/DMA error flags and the DMA window violation flag.
// LED7 DDR diag or NPU/DMA/window error, LED6 DDR ready, LED5 core heartbeat, LED4 CPD lock, LED3 DDR PLL lock,
// LED2 UART TX activity, LED1 CPU out of reset, LED0 CPU clock heartbeat (LED0-6 as soc_linux_top).
module soc_linux_npu_top #(
    parameter POR_CYCLES = 270000,
    parameter BLINK_CYCLES = 46875000,
    parameter LED_ACTIVE_LOW = 0,
    parameter CPU_INIT_LOW = "ram-low.hex", parameter CPU_INIT_HIGH = "ram-high.hex",
    parameter CPU_DEBOUNCE = 1000000, parameter CPU_LED_CYCLES = 50000000,
    parameter [31:0] DDR_BYTES = 32'h40000000,
    parameter [31:0] DDR_EXEC_BYTES = 32'h10000000,
    parameter CLINT_TICK_DIVIDER = 1,
    parameter MMU = 0,
    parameter DDR_LINEBUF = 0,
    parameter DDR_BURST = 0,             // as soc_linux_top
    parameter DCACHE_BYTES = 2048,       // as soc_linux_top
    parameter ICACHE_BYTES = 16384,      // as soc_linux_top
    parameter ICACHE_META_LUTRAM = 0,     // I-cache valid/LRU in LUT-RAM (pipelined_icache MetaLutRam); 0 = unchanged
    parameter BTB_LUTRAM = 0,             // BTB tables in LUT-RAM (branch_predictor LutRam); 0 = unchanged
    parameter TRACE = 0,
    parameter [31:0] TRACE_WIN_LO = 32'h0, TRACE_WIN_HI = 32'h0, TRACE_PC_LO = 32'h0, TRACE_PC_HI = 32'h0,
    // NPU side (npu_v5_eth_top.v defaults)
    parameter ENABLE_NPU = 1,
    parameter ENABLE_ETH = 1,
    parameter UART_TX_DEPTH = 128,          // console UART FIFOs; the NPU DTB declares altr,16550-FIFO128 (TX >= 128)
    parameter UART_RX_DEPTH = 256,
    parameter ETH_DIAG = 1,                 // Ethernet RX diagnostics readable (docs/soc/pnr_optimization_report.md C1)
    parameter DEBOUNCE_CYCLES = 937500,
    parameter UART_DIV = 102,               // only reported at 0x00C (no NPU UART in this SoC)
    parameter MAX_BURST = 16, parameter MAX_OUT = 4,
    parameter [24:0] RX_TIMEOUT = 25'd18750000,
    parameter [47:0] LOCAL_MAC = 48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP = 32'hC0A8010B,   // 192.168.1.11
    parameter [15:0] LOCAL_PORT = 16'd5005,
    parameter PHY_RST_CYCLES = 540000,      // RTL8211F PHYRSTB low time, free_clk cycles (20 ms)
    // Soft reset key: hold KEY1 for SOFT_KEY_CYCLES (2 s at 27 MHz) while the NPU, its DMA and the host link have been
    // idle for SOFT_IDLE_CYCLES (1 ms): PHY reset pulse + RX PLL reset + reset of the NPU / DMA / Ethernet front end.
    parameter SOFT_KEY_CYCLES = 54000000, parameter SOFT_IDLE_CYCLES = 27000, parameter SOFT_TAIL_CYCLES = 27000,
    parameter [31:0] NPU_DDR_BASE = 32'h10000000   // HMIC address of NPU address 0 (CPU 0xD000_0000)
) (
    input wire free_clk, ref_clk_p, ref_clk_n, key0_n, key1_n,
    input wire uart_rx,
    output wire [7:0] led, output wire uart_tx,
    output wire mem_cs_n, mem_rst_n, mem_ck, mem_ck_n, mem_cke,
    output wire mem_ras_n, mem_cas_n, mem_we_n, mem_odt,
    output wire [14:0] mem_a, output wire [2:0] mem_ba,
    inout wire [3:0] mem_dqs, mem_dqs_n,
    inout wire [31:0] mem_dq, output wire [3:0] mem_dm,
    input wire rgmii_rxc, input wire rgmii_rx_ctl, input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, output wire rgmii_tx_ctl, output wire [3:0] rgmii_txd, output wire phy_rstn
);
    localparam LEN_W = 24;
    wire por_ready;
    wire ref_clk, core_clk, pll_lock, cpd_lock, init_done, init_fail, align_error;
    reg [1:0] reset_sync = 0, ready_sync = 0;
    wire rst_n = reset_sync[1];
    wire memory_ready = ready_sync[1];
    reg ddr_diag = 0;
    v21_board_reset #(.POR_CYCLES(POR_CYCLES), .LOCK_LOSS_RESET(0)) reset_control(
        .free_clk(free_clk), .pll_lock(pll_lock), .ddr_reset_n(por_ready));
    always @(posedge core_clk or negedge por_ready) begin
        if (!por_ready) begin reset_sync <= 0; ready_sync <= 0; ddr_diag <= 0; end
        else begin
            reset_sync <= {reset_sync[0], 1'b1};
            ready_sync <= {ready_sync[0], init_done};
            if (init_fail || align_error) ddr_diag <= 1'b1;
        end
    end
    GTP_INBUFDS refclk_inbuf(.O(ref_clk), .I(ref_clk_p), .IB(ref_clk_n));
    // PHY hardware reset (phyrst-v2): one pulse after configuration, timed by free_clk only
    localparam PHY_RST_W = (PHY_RST_CYCLES <= 1) ? 1 : $clog2(PHY_RST_CYCLES);
    reg [PHY_RST_W-1:0] phy_rst_count = 0;
    reg phy_rstn_r = 1'b0;
    wire soft_fire;
    always @(posedge free_clk)
        if (soft_fire) begin phy_rstn_r <= 1'b0; phy_rst_count <= 0; end      // soft reset key: PHY reset again
        else if (!phy_rstn_r) begin
            if (PHY_RST_CYCLES <= 1 || phy_rst_count >= PHY_RST_CYCLES - 1) phy_rstn_r <= 1'b1;
            else phy_rst_count <= phy_rst_count + 1'b1;
        end
    assign phy_rstn = phy_rstn_r;
    // ---------------- soft reset key (free_clk): long press KEY1 while idle ----------------
    // Idle = the NPU, the DMA engine (no AXI transaction outstanding), the host link and the CPU window are all quiet,
    // seen continuously for SOFT_IDLE_CYCLES. A press while busy does nothing, so Linux and DDR are never disturbed.
    wire idle_core;
    reg [1:0] sk_s = 2'b11, idle_s = 2'b00;
    reg [$clog2(SOFT_KEY_CYCLES+1)-1:0] sk_cnt = 0;
    reg [$clog2(SOFT_IDLE_CYCLES+1)-1:0] idle_cnt = 0;
    reg [$clog2(SOFT_TAIL_CYCLES+1)-1:0] tail_cnt = 0;
    reg sk_done = 0, soft_active = 0;
    always @(posedge free_clk) begin
        sk_s <= {sk_s[0], key1_n}; idle_s <= {idle_s[0], idle_core};
        if (sk_s[1]) begin sk_cnt <= 0; sk_done <= 0; end
        else if (sk_cnt < SOFT_KEY_CYCLES) sk_cnt <= sk_cnt + 1'b1;
        if (!idle_s[1]) idle_cnt <= 0; else if (idle_cnt < SOFT_IDLE_CYCLES) idle_cnt <= idle_cnt + 1'b1;
        if (soft_fire) begin sk_done <= 1'b1; soft_active <= 1'b1; tail_cnt <= 0; end
        else if (soft_active && phy_rstn_r) begin
            if (tail_cnt >= SOFT_TAIL_CYCLES) soft_active <= 1'b0; else tail_cnt <= tail_cnt + 1'b1;
        end
    end
    assign soft_fire = !sk_s[1] && sk_cnt >= SOFT_KEY_CYCLES && idle_cnt >= SOFT_IDLE_CYCLES && !sk_done && !soft_active;
    // reset of the NPU section in the core clock: asserted while soft_active, released synchronously
    reg [1:0] soft_s; reg nrst_n;
    always @(posedge core_clk or negedge rst_n)
        if (!rst_n) begin soft_s <= 2'b11; nrst_n <= 1'b0; end
        else begin soft_s <= {soft_s[0], soft_active}; nrst_n <= !soft_s[1]; end

    // heartbeat (LED5) and KEY1 (clear NPU errors), core clock
    localparam DB_W = (DEBOUNCE_CYCLES <= 1) ? 1 : $clog2(DEBOUNCE_CYCLES);
    reg blink = 0;
    integer blink_count = 0;
    reg [1:0] k1s; reg k1n; reg [DB_W-1:0] k1c; reg key1_pulse;
    always @(posedge core_clk or negedge rst_n) begin
        if (!rst_n) begin blink <= 0; blink_count <= 0; k1s <= 2'b11; k1n <= 1; k1c <= 0; key1_pulse <= 0; end
        else begin
            if (blink_count >= BLINK_CYCLES - 1) begin blink_count <= 0; blink <= !blink; end
            else blink_count <= blink_count + 1;
            k1s <= {k1s[0], key1_n}; key1_pulse <= 0;
            if (k1s[1] == k1n) k1c <= 0;
            else if (DEBOUNCE_CYCLES <= 1 || k1c >= DEBOUNCE_CYCLES - 1) begin
                k1n <= k1s[1]; k1c <= 0; if (!k1s[1]) key1_pulse <= 1;
            end else k1c <= k1c + 1'b1;
        end
    end

    // ---------------- DDR: arbiter S0 = NPU DMA (through npu_win), S1 = CPU bridge ----------------
    wire [31:0] d_araddr, d_awaddr;
    wire [7:0] d_arlen, d_awlen, d_arid, d_awid, d_rid, d_bid;
    wire [2:0] d_arsize, d_awsize; wire [1:0] d_arburst, d_awburst;
    wire d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire [255:0] d_rdata, d_wdata; wire [31:0] d_wstrb; wire [1:0] d_rresp, d_bresp;
    wire [31:0] w_araddr, w_awaddr; wire [7:0] w_arlen, w_awlen; wire [2:0] w_arsize, w_awsize;
    wire [1:0] w_arburst, w_awburst, w_rresp, w_bresp;
    wire w_arvalid, w_arready, w_rlast, w_rvalid, w_rready, w_awvalid, w_awready, w_wlast, w_wvalid, w_wready, w_bvalid, w_bready;
    wire [255:0] w_rdata, w_wdata; wire [31:0] w_wstrb;
    wire [31:0] c_araddr, c_awaddr; wire [7:0] c_arlen, c_awlen; wire [2:0] c_arsize, c_awsize;
    wire [1:0] c_arburst, c_awburst, c_rresp, c_bresp;
    wire c_arvalid, c_arready, c_rlast, c_rvalid, c_rready, c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready;
    wire [255:0] c_rdata, c_wdata; wire [31:0] c_wstrb;
    // npu_win: NPU address a -> HMIC NPU_DDR_BASE | a[27:0]. a[31:28] != 0 is a violation (sticky win_err); the
    // access still lands inside the window. A burst starting below 256 MiB ends at most 512 B past the window top,
    // in HMIC 0x2000_0000+, which nothing owns (plan 2.1).
    wire [31:0] wm_araddr = NPU_DDR_BASE | {4'h0, w_araddr[27:0]};
    wire [31:0] wm_awaddr = NPU_DDR_BASE | {4'h0, w_awaddr[27:0]};
    wire win_bad = (w_arvalid && w_araddr[31:28] != 4'h0) || (w_awvalid && w_awaddr[31:28] != 4'h0);
    wire [255:0] a_rdata; wire [1:0] a_rresp, a_bresp, a_rvalid, a_bvalid; wire a_rlast;
    soc_ddr_arbiter u_arb(.clk(core_clk), .rst_n(rst_n),
        .s_awaddr({c_awaddr, wm_awaddr}), .s_awlen({c_awlen, w_awlen}), .s_awsize({c_awsize, w_awsize}),
        .s_awburst({c_awburst, w_awburst}), .s_awvalid({c_awvalid, w_awvalid}), .s_awready({c_awready, w_awready}),
        .s_wdata({c_wdata, w_wdata}), .s_wstrb({c_wstrb, w_wstrb}), .s_wlast({c_wlast, w_wlast}),
        .s_wvalid({c_wvalid, w_wvalid}), .s_wready({c_wready, w_wready}),
        .s_bresp(a_bresp), .s_bvalid(a_bvalid), .s_bready({c_bready, w_bready}),
        .s_araddr({c_araddr, wm_araddr}), .s_arlen({c_arlen, w_arlen}), .s_arsize({c_arsize, w_arsize}),
        .s_arburst({c_arburst, w_arburst}), .s_arvalid({c_arvalid, w_arvalid}), .s_arready({c_arready, w_arready}),
        .s_rdata(a_rdata), .s_rresp(a_rresp), .s_rlast(a_rlast), .s_rvalid(a_rvalid), .s_rready({c_rready, w_rready}),
        .m_awaddr(d_awaddr), .m_awlen(d_awlen), .m_awsize(d_awsize), .m_awburst(d_awburst),
        .m_awvalid(d_awvalid), .m_awready(d_awready),
        .m_wdata(d_wdata), .m_wstrb(d_wstrb), .m_wlast(d_wlast), .m_wvalid(d_wvalid), .m_wready(d_wready),
        .m_bresp(d_bresp), .m_bvalid(d_bvalid), .m_bready(d_bready),
        .m_araddr(d_araddr), .m_arlen(d_arlen), .m_arsize(d_arsize), .m_arburst(d_arburst),
        .m_arvalid(d_arvalid), .m_arready(d_arready),
        .m_rdata(d_rdata), .m_rresp(d_rresp), .m_rlast(d_rlast), .m_rvalid(d_rvalid), .m_rready(d_rready),
        .m_awid(d_awid), .m_arid(d_arid));
    assign w_rdata = a_rdata, w_rresp = a_rresp, w_rlast = a_rlast, w_rvalid = a_rvalid[0];
    assign c_rdata = a_rdata, c_rresp = a_rresp, c_rlast = a_rlast, c_rvalid = a_rvalid[1];
    assign w_bresp = a_bresp, w_bvalid = a_bvalid[0], c_bresp = a_bresp, c_bvalid = a_bvalid[1];

    // ---------------- CPU clock domain ----------------
    wire [3:0] status;
    wire soc_req, soc_we, soc_gnt, soc_done, cpu_rst;
    wire [15:0] soc_addr; wire [31:0] soc_wdata; reg [31:0] reg_rdata;
    soc_linux_domain #(.InitLow(CPU_INIT_LOW), .InitHigh(CPU_INIT_HIGH), .DdrBytes(DDR_BYTES),
        .DdrExecBytes(DDR_EXEC_BYTES), .ClintTickDivider(CLINT_TICK_DIVIDER), .DebounceCycles(CPU_DEBOUNCE),
        .LedCycles(CPU_LED_CYCLES), .Mmu(MMU), .DdrLineBuf(DDR_LINEBUF), .DdrBurst(DDR_BURST), .DCacheBytes(DCACHE_BYTES), .ICacheBytes(ICACHE_BYTES), .BtbLutRam(BTB_LUTRAM), .IMetaLutRam(ICACHE_META_LUTRAM), .Trace(TRACE),
        .TraceWinLo(TRACE_WIN_LO), .TraceWinHi(TRACE_WIN_HI), .TracePcLo(TRACE_PC_LO), .TracePcHi(TRACE_PC_HI),
        .Npu(1), .UartTxDepth(UART_TX_DEPTH), .UartRxDepth(UART_RX_DEPTH)) u_cpu (
        .clk27_i(free_clk), .key_reset_n_i(key0_n), .uart_rx_i(uart_rx), .uart_tx_o(uart_tx), .status_o(status),
        .core_clk_i(core_clk), .core_rst_n_i(rst_n), .mem_ready_i(memory_ready),
        .m_awaddr(c_awaddr), .m_awlen(c_awlen), .m_awsize(c_awsize), .m_awburst(c_awburst),
        .m_awvalid(c_awvalid), .m_awready(c_awready),
        .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wlast(c_wlast), .m_wvalid(c_wvalid), .m_wready(c_wready),
        .m_bresp(c_bresp), .m_bvalid(c_bvalid), .m_bready(c_bready),
        .m_araddr(c_araddr), .m_arlen(c_arlen), .m_arsize(c_arsize), .m_arburst(c_arburst),
        .m_arvalid(c_arvalid), .m_arready(c_arready),
        .m_rdata(c_rdata), .m_rresp(c_rresp), .m_rlast(c_rlast), .m_rvalid(c_rvalid), .m_rready(c_rready),
        .n_req_o(soc_req), .n_we_o(soc_we), .n_addr_o(soc_addr), .n_wdata_o(soc_wdata),
        .n_gnt_i(soc_gnt), .n_done_i(soc_done), .n_rdata_i(reg_rdata), .cpu_rst_o(cpu_rst));
    (* syn_preserve = 1 *) reg [1:0] cpu_rst_sync;     // CPU reset level -> core clock (OWNER auto-release)
    always @(posedge core_clk or negedge rst_n)
        if (!rst_n) cpu_rst_sync <= 2'b11; else cpu_rst_sync <= {cpu_rst_sync[0], cpu_rst};
    wire cpu_in_reset = cpu_rst_sync[1];

    // ---------------- NPU section (core clock), from npu_v5_eth_top.v ----------------
    reg [15:0] baud_div;
    wire tx_v; wire [7:0] tx_d;
    reg sel_udp, feeding, resp_seen;
    wire l_rx_v, l_tx_rdy; wire [7:0] l_rx_d;
    reg [8:0] cfg_burst; reg [3:0] cfg_out;
    wire rd_err, wr_err;
    wire [31:0] stat_ar, stat_aw; wire [15:0] rlat_min, rlat_max;
    wire m_rcv, m_rcr, m_rv, m_rr, m_ridle, m_wcv, m_wcr, m_wv, m_wr, m_widle;
    wire [31:0] m_rca, m_wca; wire [LEN_W-1:0] m_rcl, m_wcl;
    wire [255:0] m_rd, m_wd; wire [31:0] m_ws;
    wire h_own, h_rcv, h_rr, h_wcv, h_wv, h_clear;
    wire [31:0] h_rca, h_wca; wire [LEN_W-1:0] h_rcl, h_wcl;
    wire [255:0] h_wd; wire [31:0] h_ws;
    reg npu_start; reg [31:0] npu_desc; reg [15:0] npu_first, npu_stop; reg npu_done_s;
    wire n_own, n_rcv, n_rr, n_wcv, n_wv, npu_busy, npu_done;
    wire [31:0] n_rca, n_wca, n_ws, npu_cycles, perf_rdata; wire [LEN_W-1:0] n_rcl, n_wcl; wire [255:0] n_wd;
    wire [7:0] npu_err; wire [15:0] npu_layer;
    // DMA owner: host link or NPU (no bench in this SoC)
    assign m_rcv = h_own ? h_rcv : n_rcv;  assign m_rca = h_own ? h_rca : n_rca;
    assign m_rcl = h_own ? h_rcl : n_rcl;  assign m_rr  = h_own ? h_rr  : n_rr;
    assign m_wcv = h_own ? h_wcv : n_wcv;  assign m_wca = h_own ? h_wca : n_wca;
    assign m_wcl = h_own ? h_wcl : n_wcl;  assign m_wv  = h_own ? h_wv  : n_wv;
    assign m_wd  = h_own ? h_wd  : n_wd;   assign m_ws  = h_own ? h_ws  : n_ws;
    reg clear_err_r;
    v5_wdma #(.MAX_BURST(MAX_BURST), .MAX_OUT(MAX_OUT), .LEN_W(LEN_W)) wdma(
        .clk(core_clk), .rst_n(nrst_n), .cfg_burst(cfg_burst), .cfg_out(cfg_out),
        .clear_err(h_clear || clear_err_r), .rd_err(rd_err), .wr_err(wr_err),
        .rd_cmd_valid(m_rcv), .rd_cmd_ready(m_rcr), .rd_cmd_addr(m_rca), .rd_cmd_lines(m_rcl),
        .rd_valid(m_rv), .rd_data(m_rd), .rd_ready(m_rr), .rd_idle(m_ridle),
        .wr_cmd_valid(m_wcv), .wr_cmd_ready(m_wcr), .wr_cmd_addr(m_wca), .wr_cmd_lines(m_wcl),
        .wr_valid(m_wv), .wr_ready(m_wr), .wr_data(m_wd), .wr_strb(m_ws), .wr_idle(m_widle),
        .stat_ar(stat_ar), .stat_aw(stat_aw), .stat_rlat_min(rlat_min), .stat_rlat_max(rlat_max),
        .stat_clear(clear_err_r),
        .m_axi_araddr(w_araddr), .m_axi_arlen(w_arlen), .m_axi_arsize(w_arsize), .m_axi_arburst(w_arburst),
        .m_axi_arvalid(w_arvalid), .m_axi_arready(w_arready), .m_axi_rdata(w_rdata), .m_axi_rresp(w_rresp),
        .m_axi_rlast(w_rlast), .m_axi_rvalid(w_rvalid), .m_axi_rready(w_rready),
        .m_axi_awaddr(w_awaddr), .m_axi_awlen(w_awlen), .m_axi_awsize(w_awsize), .m_axi_awburst(w_awburst),
        .m_axi_awvalid(w_awvalid), .m_axi_awready(w_awready), .m_axi_wdata(w_wdata), .m_axi_wstrb(w_wstrb),
        .m_axi_wlast(w_wlast), .m_axi_wvalid(w_wvalid), .m_axi_wready(w_wready),
        .m_axi_bresp(w_bresp), .m_axi_bvalid(w_bvalid), .m_axi_bready(w_bready));

    // register bus: host link, or the CPU bridge for one two-cycle access while the link is idle (AXI-B1 soc_top.v)
    wire link_idle; wire reg_we, reg_re; wire [15:0] reg_addr; wire [31:0] reg_wdata;
    wire lk_we, lk_re; wire [15:0] lk_addr; wire [31:0] lk_wdata;
    reg [31:0] mbox_go, mbox_st;
    reg soc_hold;
    assign soc_gnt = soc_req && link_idle && !soc_hold, soc_done = soc_hold;
    always @(posedge core_clk or negedge rst_n) if (!rst_n) soc_hold <= 0; else soc_hold <= soc_gnt;
    wire soc_sel = soc_gnt || soc_hold;
    assign reg_we = soc_sel ? (soc_gnt && soc_we) : lk_we;  assign reg_re = soc_sel ? (soc_gnt && !soc_we) : lk_re;
    assign reg_addr = soc_sel ? soc_addr : lk_addr;         assign reg_wdata = soc_sel ? soc_wdata : lk_wdata;
    // OWNER (plan 2.3): cpu_own=1 -> the CPU may start the NPU and the host link's DMA commands answer busy;
    // cpu_own=0 (HOST, reset value) -> host link as in npu_v5_eth_top. NPU-control writes from the non-owner are
    // dropped: CLEAR 0x084, bench start 0x044, NPU CTRL/DESC/FIRST/STOP 0x100-0x10C.
    reg cpu_own, win_err;
    assign idle_core = m_ridle && m_widle && !npu_busy && !npu_start && !cpu_own && !h_own && link_idle;
    wire ctl_reg = reg_addr == 16'h0084 || reg_addr == 16'h0044 || (reg_addr >= 16'h0100 && reg_addr <= 16'h010C);
    wire ctl_ok = !ctl_reg || (soc_gnt ? cpu_own : !cpu_own);
    wire [15:0] st_ok, st_crc, st_drop, st_ferr, st_tmo;
    reg [63:0] cyc; reg [31:0] cyc_hi_l, scratch;
    v5_host_link #(.LEN_W(LEN_W), .RX_TIMEOUT(RX_TIMEOUT)) link(.clk(core_clk), .rst_n(nrst_n),
        .rx_valid(l_rx_v), .rx_data(l_rx_d), .rx_ferr(1'b0),
        .tx_valid(tx_v), .tx_ready(l_tx_rdy), .tx_data(tx_d), .link_idle(link_idle),
        .ddr_ready(memory_ready), .ddr_busy(npu_busy || npu_start || cpu_own),
        .reg_we(lk_we), .reg_re(lk_re), .reg_addr(lk_addr), .reg_wdata(lk_wdata), .reg_rdata(reg_rdata),
        .own(h_own),
        .rd_cmd_valid(h_rcv), .rd_cmd_ready(m_rcr && h_own), .rd_cmd_addr(h_rca), .rd_cmd_lines(h_rcl),
        .rd_valid(m_rv && h_own), .rd_data(m_rd), .rd_ready(h_rr), .rd_idle(m_ridle),
        .wr_cmd_valid(h_wcv), .wr_cmd_ready(m_wcr && h_own), .wr_cmd_addr(h_wca), .wr_cmd_lines(h_wcl),
        .wr_valid(h_wv), .wr_ready(m_wr && h_own), .wr_data(h_wd), .wr_strb(h_ws),
        .wr_idle(m_widle), .dma_err(rd_err || wr_err), .dma_clear(h_clear),
        .st_ok(st_ok), .st_crc(st_crc), .st_drop(st_drop), .st_ferr(st_ferr), .st_tmo(st_tmo));

    // Ethernet front end (npu_v5_eth_top.v): one UDP datagram = one v5proto request; no UART alternative here.
    wire e_rx_valid, e_rx_last, e_tx_full; wire [7:0] e_rx_data; wire [31:0] eth_status;
    wire [511:0] eth_rx_diag;
    wire [31:0] eth_snap_seq; wire [127:0] eth_snap;
    wire [31:0] eth_cap_status, eth_cap_generation, eth_cap_data;
    wire [191:0] eth_cap_record;
    wire eth_core_rst_n;
    wire e_pop = feeding && e_rx_valid;
    assign l_rx_v = sel_udp && e_pop;
    assign l_rx_d = e_rx_data;
    assign l_tx_rdy = sel_udp ? !e_tx_full : 1'b1;      // a response outside a datagram has nowhere to go
    wire e_tx_we = sel_udp && tx_v && !e_tx_full;
    wire e_tx_end = sel_udp && !feeding && link_idle && resp_seen;
    always @(posedge core_clk or negedge nrst_n) begin
        if (!nrst_n) begin sel_udp <= 0; feeding <= 0; resp_seen <= 0; end
        else begin
            if (!sel_udp) begin
                if (link_idle && e_rx_valid) begin sel_udp <= 1; feeding <= 1; resp_seen <= 0; end
            end else begin
                if (e_pop && e_rx_last) feeding <= 0;
                if (e_tx_we) resp_seen <= 1;
                if (!feeding && link_idle) begin sel_udp <= 0; resp_seen <= 0; end
            end
            if (!eth_core_rst_n) feeding <= 0;
        end
    end
    // Always built at the top as "eth" (pins_eth_rgmii.fdc names eth.phy.u_pll). ENABLE_ETH=0 (simulation only)
    // disconnects its datagram side, so a testbench can drive e_rx_* / read e_tx_* directly.
    wire x_rx_valid, x_rx_last, x_tx_full; wire [7:0] x_rx_data;
    v5_eth_front #(.LOCAL_MAC(LOCAL_MAC), .LOCAL_IP(LOCAL_IP), .LOCAL_PORT(LOCAL_PORT)) eth(
        .rgmii_rxc(rgmii_rxc), .rgmii_rx_ctl(rgmii_rx_ctl), .rgmii_rxd(rgmii_rxd),
        .rgmii_txc(rgmii_txc), .rgmii_tx_ctl(rgmii_tx_ctl), .rgmii_txd(rgmii_txd), .phy_rstn(),
        .clk(core_clk), .rst_n(nrst_n), .pll_rst(soft_active), .rx_valid(x_rx_valid), .rx_data(x_rx_data), .rx_last(x_rx_last),
        .rx_re(ENABLE_ETH && e_pop),
        .tx_we(ENABLE_ETH && e_tx_we), .tx_wd(tx_d), .tx_end(ENABLE_ETH && e_tx_end), .tx_full(x_tx_full),
        .status(eth_status), .rx_diag(eth_rx_diag),
        .diag_snap_re(reg_re && (reg_addr == 16'h0180)), .diag_snap_seq(eth_snap_seq), .diag_snap(eth_snap),
        .capture_arm_re(reg_re && (reg_addr == 16'h0198)), .capture_raddr(reg_addr[10:2]),
        .capture_status(eth_cap_status), .capture_generation(eth_cap_generation),
        .capture_record(eth_cap_record), .capture_rdata(eth_cap_data), .eth_core_rst_n(eth_core_rst_n));
    assign e_rx_valid = ENABLE_ETH && x_rx_valid, e_rx_last = ENABLE_ETH && x_rx_last;
    assign e_rx_data = ENABLE_ETH ? x_rx_data : 8'd0, e_tx_full = ENABLE_ETH && x_tx_full;
    // ETH_DIAG = 0: the RX diagnostic counters, frame snapshot and capture RAM (0x134-0x1B8, 0x800-0xFFC) read 0 and
    // synthesis drops their unused logic; the datagram path, 0x130 status and all other registers are unchanged.
    wire [511:0] d_rx_diag = ETH_DIAG ? eth_rx_diag : 512'd0;
    wire [31:0] d_snap_seq = ETH_DIAG ? eth_snap_seq : 32'd0; wire [127:0] d_snap = ETH_DIAG ? eth_snap : 128'd0;
    wire [31:0] d_cap_status = ETH_DIAG ? eth_cap_status : 32'd0, d_cap_generation = ETH_DIAG ? eth_cap_generation : 32'd0;
    wire [31:0] d_cap_data = ETH_DIAG ? eth_cap_data : 32'd0; wire [191:0] d_cap_record = ETH_DIAG ? eth_cap_record : 192'd0;

    generate if (ENABLE_NPU) begin : npu_g
        v5_npu #(.P(8), .LEN_W(LEN_W)) npu(.clk(core_clk), .rst_n(nrst_n),
            .start(npu_start), .desc_base(npu_desc), .first_layer(npu_first), .stop_after(npu_stop),
            .busy(npu_busy), .done(npu_done), .error(npu_err), .cur_layer(npu_layer), .run_cycles(npu_cycles),
            .perf_raddr(reg_addr[14:2] - 13'h400), .perf_rdata(perf_rdata), .own(n_own),
            .rd_cmd_valid(n_rcv), .rd_cmd_ready(m_rcr && n_own && !h_own), .rd_cmd_addr(n_rca), .rd_cmd_lines(n_rcl),
            .rd_valid(m_rv && n_own && !h_own), .rd_data(m_rd), .rd_ready(n_rr), .rd_idle(m_ridle),
            .wr_cmd_valid(n_wcv), .wr_cmd_ready(m_wcr && n_own && !h_own), .wr_cmd_addr(n_wca), .wr_cmd_lines(n_wcl),
            .wr_valid(n_wv), .wr_ready(m_wr && n_own && !h_own), .wr_data(n_wd), .wr_strb(n_ws),
            .wr_idle(m_widle), .dma_err(rd_err || wr_err));
    end else begin : no_npu
        assign n_own = 0, n_rcv = 0, n_rr = 0, n_wcv = 0, n_wv = 0, npu_busy = 0, npu_done = 0;
        assign n_rca = 0, n_wca = 0, n_ws = 0, npu_cycles = 0, perf_rdata = 0, n_rcl = 0, n_wcl = 0, n_wd = 0, npu_err = 0, npu_layer = 0;
    end endgenerate

    localparam [7:0] MB8 = MAX_BURST, MO8 = MAX_OUT;
    localparam [31:0] BUILD = {8'd8, 8'd0, MB8, MO8};
    always @* begin
        case (reg_addr)
            16'h0000: reg_rdata = 32'h56354841;
            16'h0004: reg_rdata = BUILD;
            16'h0008: reg_rdata = {22'd0, ddr_diag, cpd_lock, pll_lock, 3'd0, wr_err, rd_err, 1'b0, memory_ready};
            16'h000C: reg_rdata = {16'd0, baud_div};
            16'h0010: reg_rdata = cyc[31:0];
            16'h0014: reg_rdata = cyc_hi_l;
            16'h0018: reg_rdata = {12'd0, cfg_out, 7'd0, cfg_burst};
            16'h001C: reg_rdata = {st_crc, st_ok};
            16'h0020: reg_rdata = {st_ferr, st_drop};
            16'h0024: reg_rdata = {16'd0, st_tmo};
            16'h0028: reg_rdata = stat_ar;
            16'h002C: reg_rdata = stat_aw;
            16'h0030: reg_rdata = {rlat_max, rlat_min};
            16'h0080: reg_rdata = scratch;
            16'h0104: reg_rdata = npu_desc;
            16'h0108: reg_rdata = {16'd0, npu_first};
            16'h010C: reg_rdata = {16'd0, npu_stop};
            16'h0110: reg_rdata = {16'd0, npu_err, 6'd0, npu_done_s, npu_busy};
            16'h0114: reg_rdata = {16'd0, npu_layer};
            16'h0118: reg_rdata = npu_cycles;
            16'h0120: reg_rdata = mbox_go;
            16'h0124: reg_rdata = mbox_st;
            16'h0130: reg_rdata = eth_status;
            16'h0134: reg_rdata = d_rx_diag[31:0];
            16'h0138: reg_rdata = d_rx_diag[63:32];
            16'h013C: reg_rdata = d_rx_diag[95:64];
            16'h0140: reg_rdata = d_rx_diag[127:96];
            16'h0144: reg_rdata = d_rx_diag[159:128];
            16'h0148: reg_rdata = d_rx_diag[191:160];
            16'h014C: reg_rdata = d_rx_diag[223:192];
            16'h0150: reg_rdata = 32'h52584431;
            16'h0154: reg_rdata = 32'h52584432;
            16'h0158: reg_rdata = d_rx_diag[255:224];
            16'h015C: reg_rdata = d_rx_diag[287:256];
            16'h0160: reg_rdata = d_rx_diag[319:288];
            16'h0164: reg_rdata = d_rx_diag[351:320];
            16'h0168: reg_rdata = d_rx_diag[383:352];
            16'h016C: reg_rdata = d_rx_diag[415:384];
            16'h0170: reg_rdata = d_rx_diag[447:416];
            16'h0174: reg_rdata = d_rx_diag[479:448];
            16'h0178: reg_rdata = d_rx_diag[511:480];
            16'h0180: reg_rdata = d_snap_seq;
            16'h0184: reg_rdata = d_snap[31:0];
            16'h0188: reg_rdata = d_snap[63:32];
            16'h018C: reg_rdata = d_snap[95:64];
            16'h0190: reg_rdata = d_snap[127:96];
            16'h0194: reg_rdata = 32'h52584433;
            16'h0198: reg_rdata = d_cap_generation;
            16'h019C: reg_rdata = d_cap_status;
            16'h01A0: reg_rdata = d_cap_generation;
            16'h01A4: reg_rdata = d_cap_record[31:0];
            16'h01A8: reg_rdata = d_cap_record[63:32];
            16'h01AC: reg_rdata = d_cap_record[95:64];
            16'h01B0: reg_rdata = d_cap_record[127:96];
            16'h01B4: reg_rdata = d_cap_record[159:128];
            16'h01B8: reg_rdata = d_cap_record[191:160];
            16'h01C0: reg_rdata = {win_err, 29'd0, cpu_in_reset, cpu_own};
            16'h01C4: reg_rdata = 32'h4C4E4531;      // "LNE1": Linux + NPU + Ethernet SoC, contract C1
            default:  reg_rdata = (reg_addr >= 16'h0800 && reg_addr < 16'h1000 && reg_addr[1:0] == 0) ? d_cap_data :
                                  (reg_addr >= 16'h1000 && reg_addr < 16'h9000) ? perf_rdata : 32'hDEADBEEF;
        endcase
    end
    always @(posedge core_clk or negedge rst_n) begin
        if (!rst_n) begin
            baud_div <= UART_DIV; cfg_burst <= MAX_BURST; cfg_out <= MAX_OUT;
            scratch <= 0; cyc <= 0; cyc_hi_l <= 0; clear_err_r <= 0;
            npu_start <= 0; npu_desc <= 32'h00100000; npu_first <= 0; npu_stop <= 16'hffff; npu_done_s <= 0;
            mbox_go <= 0; mbox_st <= 0; cpu_own <= 0; win_err <= 0;
        end else begin
            cyc <= cyc + 1'b1; clear_err_r <= 0; npu_start <= 0;
            if (npu_done) npu_done_s <= 1;
            if (reg_re && reg_addr == 16'h0010) cyc_hi_l <= cyc[63:32];
            if (reg_we && ctl_ok) case (reg_addr)
                16'h0018: begin cfg_burst <= reg_wdata[8:0]; cfg_out <= reg_wdata[19:16]; end
                16'h0080: scratch <= reg_wdata;
                16'h0084: clear_err_r <= 1;
                16'h0100: if (reg_wdata[0] && !npu_busy && memory_ready) begin npu_start <= 1; npu_done_s <= 0; end
                16'h0104: npu_desc <= reg_wdata;
                16'h0108: npu_first <= reg_wdata[15:0];
                16'h010C: npu_stop <= reg_wdata[15:0];
                16'h0120: mbox_go <= reg_wdata;
                16'h0124: mbox_st <= reg_wdata;
                // CPU: claim only while the NPU and the host link's DMA are idle; release always.
                // Host link: may only release, and only while the NPU is idle (recovery from a stuck Linux owner).
                16'h01C0: if (soc_gnt) begin
                              if (!reg_wdata[0]) cpu_own <= 0;
                              else if (!npu_busy && !npu_start && !h_own) cpu_own <= 1;
                          end else if (!reg_wdata[0] && !npu_busy && !npu_start) cpu_own <= 0;
                default: ;
            endcase
            if (cpu_in_reset) cpu_own <= 0;
            if (win_bad) win_err <= 1;
            if (key1_pulse) clear_err_r <= 1;
            if (clear_err_r || h_clear) win_err <= 0;
        end
    end

    wire npu_fault = rd_err || wr_err || npu_err != 0 || win_err;
    wire [7:0] logic_led = {ddr_diag || npu_fault, memory_ready, blink, cpd_lock, pll_lock, status[3], status[2], status[1]};
    assign led = LED_ACTIVE_LOW ? ~logic_led : logic_led;
    ddr3_100pro_v115 I_ips_ddr_top(
        .ref_clk(ref_clk), .resetn(por_ready), .core_clk(core_clk),
        .pll_lock(pll_lock), .phy_pll_lock(), .gpll_lock(), .rst_gpll_lock(),
        .ddrphy_cpd_lock(cpd_lock), .ddr_init_done(init_done),
        .axi_araddr(d_araddr[29:0]), .axi_arlen(d_arlen), .axi_arsize(d_arsize), .axi_arburst(d_arburst),
        .axi_arvalid(d_arvalid), .axi_arready(d_arready),
        .axi_rdata(d_rdata), .axi_rresp(d_rresp), .axi_rlast(d_rlast), .axi_rvalid(d_rvalid), .axi_rready(d_rready),
        .axi_awaddr(d_awaddr[29:0]), .axi_awlen(d_awlen), .axi_awsize(d_awsize), .axi_awburst(d_awburst),
        .axi_awvalid(d_awvalid), .axi_awready(d_awready),
        .axi_wdata(d_wdata), .axi_wstrb(d_wstrb), .axi_wlast(d_wlast), .axi_wvalid(d_wvalid), .axi_wready(d_wready),
        .axi_bresp(d_bresp), .axi_bvalid(d_bvalid), .axi_bready(d_bready),
        .axi_arid(d_arid), .axi_awid(d_awid), .axi_rid(d_rid), .axi_bid(d_bid),
        .apb_clk(1'b0), .apb_rst_n(1'b0), .apb_sel(1'b0), .apb_enable(1'b0),
        .apb_addr(8'd0), .apb_write(1'b0), .apb_wdata(16'd0), .apb_ready(), .apb_rdata(),
        .mem_cs_n(mem_cs_n), .mem_rst_n(mem_rst_n), .mem_ck(mem_ck), .mem_ck_n(mem_ck_n),
        .mem_cke(mem_cke), .mem_ras_n(mem_ras_n), .mem_cas_n(mem_cas_n),
        .mem_we_n(mem_we_n), .mem_odt(mem_odt), .mem_a(mem_a), .mem_ba(mem_ba),
        .mem_dqs(mem_dqs), .mem_dqs_n(mem_dqs_n), .mem_dq(mem_dq), .mem_dm(mem_dm),
        .dbg_gate_start(1'b0), .dbg_cpd_start(1'b0), .dbg_ddrphy_rst_n(1'b1),
        .dbg_gpll_scan_rst(1'b0), .samp_position_dyn_adj(1'b0),
        .init_samp_position_even(32'd0), .init_samp_position_odd(32'd0),
        .wrcal_position_dyn_adj(1'b0), .init_wrcal_position(32'd0),
        .force_read_clk_ctrl(1'b0), .init_slip_step(16'd0), .init_read_clk_ctrl(12'd0),
        .debug_cpd_offset_adj(1'b0), .debug_cpd_offset_dir(1'b0), .debug_cpd_offset(10'd0),
        .ck_dly_en(1'b1), .init_ck_dly_step(8'd0),
        .dbg_ddrphy_init_fail(init_fail), .align_error(align_error),
        .debug_calib_ctrl(), .dbg_slice_status(), .dbg_slice_state(), .debug_data(),
        .dbg_dll_upd_state(), .debug_gpll_dps_phase(), .dbg_rst_dps_state(),
        .dbg_tran_err_rst_cnt(), .debug_dps_cnt_dir0(), .debug_dps_cnt_dir1(),
        .ck_dly_set_bin(), .debug_rst_state(), .debug_cpd_state()
    );
endmodule
