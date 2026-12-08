`timescale 1ns/1ps
// Linux SoC FPGA top (Linux D1). Board-level structure follows rtl/soc/soc_top.v (AXI-B1): same board reset
// (v21_board_reset), same DDR3 IP instance name I_ips_ddr_top at the FPGA top (verified FDC/RCF hierarchy),
// same soc_ddr_arbiter in front of HMIC_S. No NPU, no wdma, no host link, no HDMI: arbiter port S0 (the NPU/wdma
// master in soc_top) is tied idle, S1 is the CPU DDR bridge. The board UART pins belong to the Linux console
// (16550 subset in soc_linux_domain). KEY0 resets the CPU; KEY1 is unused.
// LED7 DDR init failure/align error (latched), LED6 DDR ready, LED5 core heartbeat, LED4 CPD lock, LED3 DDR PLL lock,
// LED2 UART TX activity, LED1 CPU out of reset, LED0 CPU clock heartbeat.
module soc_linux_top #(
    parameter POR_CYCLES = 270000,
    parameter BLINK_CYCLES = 46875000,
    parameter LED_ACTIVE_LOW = 0,
    parameter CPU_INIT_LOW = "ram-low.hex", parameter CPU_INIT_HIGH = "ram-high.hex",
    parameter CPU_DEBOUNCE = 1000000, parameter CPU_LED_CYCLES = 50000000,
    parameter [31:0] DDR_BYTES = 32'h40000000,
    parameter [31:0] DDR_EXEC_BYTES = 32'h10000000,
    parameter CLINT_TICK_DIVIDER = 1,
    parameter MMU = 0,                   // Linux MMU: S privilege + Sv32 (0 = NOMMU SoC)
    // debug trace (docs/linux/MMU_TRACE.md): 0 = not built; windows are the cold-reset filter defaults
    parameter DDR_LINEBUF = 0,           // DDR bridge one-line read buffer (docs/linux/MMU_PERF.md); 0 = unchanged
    parameter DDR_BURST = 0,             // AXI INCR line bursts for cache fills (docs/linux/BURST_DESIGN.md); 0 = unchanged
    parameter DCACHE_BYTES = 2048,       // D-cache capacity (docs/linux/PERF_NEXT.md B1); 2048 = unchanged
    parameter ICACHE_BYTES = 16384,      // I-cache capacity (docs/linux/PERF_NEXT.md 4.3); 16384 = unchanged
    parameter ICACHE_META_LUTRAM = 0,     // I-cache valid/LRU in LUT-RAM (pipelined_icache MetaLutRam); 0 = unchanged
    parameter BTB_LUTRAM = 0,             // BTB tables in LUT-RAM (branch_predictor LutRam); 0 = unchanged
    parameter TRACE = 0,
    parameter [31:0] TRACE_WIN_LO = 32'h0, TRACE_WIN_HI = 32'h0, TRACE_PC_LO = 32'h0, TRACE_PC_HI = 32'h0
) (
    input wire free_clk, ref_clk_p, ref_clk_n, key0_n, key1_n,
    input wire uart_rx,
    output wire [7:0] led, output wire uart_tx,
    output wire mem_cs_n, mem_rst_n, mem_ck, mem_ck_n, mem_cke,
    output wire mem_ras_n, mem_cas_n, mem_we_n, mem_odt,
    output wire [14:0] mem_a, output wire [2:0] mem_ba,
    inout wire [3:0] mem_dqs, mem_dqs_n,
    inout wire [31:0] mem_dq, output wire [3:0] mem_dm
);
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
    reg blink = 0;
    integer blink_count = 0;
    always @(posedge core_clk or negedge rst_n) begin
        if (!rst_n) begin blink <= 0; blink_count <= 0; end
        else if (blink_count >= BLINK_CYCLES - 1) begin blink_count <= 0; blink <= !blink; end
        else blink_count <= blink_count + 1;
    end
    // ---------------- DDR arbiter: S0 idle (no NPU), S1 = CPU bridge ----------------
    wire [31:0] d_araddr, d_awaddr;
    wire [7:0] d_arlen, d_awlen, d_arid, d_awid, d_rid, d_bid;
    wire [2:0] d_arsize, d_awsize; wire [1:0] d_arburst, d_awburst;
    wire d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire [255:0] d_rdata, d_wdata; wire [31:0] d_wstrb; wire [1:0] d_rresp, d_bresp;
    wire [31:0] c_araddr, c_awaddr; wire [7:0] c_arlen, c_awlen; wire [2:0] c_arsize, c_awsize;
    wire [1:0] c_arburst, c_awburst, c_rresp, c_bresp;
    wire c_arvalid, c_arready, c_rlast, c_rvalid, c_rready, c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready;
    wire [255:0] c_rdata, c_wdata; wire [31:0] c_wstrb;
    wire w_arready, w_awready, w_wready;
    wire [255:0] a_rdata; wire [1:0] a_rresp, a_bresp, a_rvalid, a_bvalid; wire a_rlast;
    soc_ddr_arbiter u_arb(.clk(core_clk), .rst_n(rst_n),
        .s_awaddr({c_awaddr, 32'd0}), .s_awlen({c_awlen, 8'd0}), .s_awsize({c_awsize, 3'd0}),
        .s_awburst({c_awburst, 2'd1}), .s_awvalid({c_awvalid, 1'b0}), .s_awready({c_awready, w_awready}),
        .s_wdata({c_wdata, 256'd0}), .s_wstrb({c_wstrb, 32'd0}), .s_wlast({c_wlast, 1'b0}),
        .s_wvalid({c_wvalid, 1'b0}), .s_wready({c_wready, w_wready}),
        .s_bresp(a_bresp), .s_bvalid(a_bvalid), .s_bready({c_bready, 1'b1}),
        .s_araddr({c_araddr, 32'd0}), .s_arlen({c_arlen, 8'd0}), .s_arsize({c_arsize, 3'd0}),
        .s_arburst({c_arburst, 2'd1}), .s_arvalid({c_arvalid, 1'b0}), .s_arready({c_arready, w_arready}),
        .s_rdata(a_rdata), .s_rresp(a_rresp), .s_rlast(a_rlast), .s_rvalid(a_rvalid), .s_rready({c_rready, 1'b1}),
        .m_awaddr(d_awaddr), .m_awlen(d_awlen), .m_awsize(d_awsize), .m_awburst(d_awburst),
        .m_awvalid(d_awvalid), .m_awready(d_awready),
        .m_wdata(d_wdata), .m_wstrb(d_wstrb), .m_wlast(d_wlast), .m_wvalid(d_wvalid), .m_wready(d_wready),
        .m_bresp(d_bresp), .m_bvalid(d_bvalid), .m_bready(d_bready),
        .m_araddr(d_araddr), .m_arlen(d_arlen), .m_arsize(d_arsize), .m_arburst(d_arburst),
        .m_arvalid(d_arvalid), .m_arready(d_arready),
        .m_rdata(d_rdata), .m_rresp(d_rresp), .m_rlast(d_rlast), .m_rvalid(d_rvalid), .m_rready(d_rready),
        .m_awid(d_awid), .m_arid(d_arid));
    assign c_rdata = a_rdata, c_rresp = a_rresp, c_rlast = a_rlast, c_rvalid = a_rvalid[1];
    assign c_bresp = a_bresp, c_bvalid = a_bvalid[1];
    // ---------------- CPU clock domain ----------------
    wire [3:0] status;
    soc_linux_domain #(.InitLow(CPU_INIT_LOW), .InitHigh(CPU_INIT_HIGH), .DdrBytes(DDR_BYTES),
        .DdrExecBytes(DDR_EXEC_BYTES), .ClintTickDivider(CLINT_TICK_DIVIDER), .DebounceCycles(CPU_DEBOUNCE),
        .LedCycles(CPU_LED_CYCLES), .Mmu(MMU), .DdrLineBuf(DDR_LINEBUF), .DdrBurst(DDR_BURST), .DCacheBytes(DCACHE_BYTES), .ICacheBytes(ICACHE_BYTES), .BtbLutRam(BTB_LUTRAM), .IMetaLutRam(ICACHE_META_LUTRAM), .Trace(TRACE),
        .TraceWinLo(TRACE_WIN_LO), .TraceWinHi(TRACE_WIN_HI), .TracePcLo(TRACE_PC_LO), .TracePcHi(TRACE_PC_HI)) u_cpu (
        .clk27_i(free_clk), .key_reset_n_i(key0_n), .uart_rx_i(uart_rx), .uart_tx_o(uart_tx), .status_o(status),
        .core_clk_i(core_clk), .core_rst_n_i(rst_n), .mem_ready_i(memory_ready),
        .m_awaddr(c_awaddr), .m_awlen(c_awlen), .m_awsize(c_awsize), .m_awburst(c_awburst),
        .m_awvalid(c_awvalid), .m_awready(c_awready),
        .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wlast(c_wlast), .m_wvalid(c_wvalid), .m_wready(c_wready),
        .m_bresp(c_bresp), .m_bvalid(c_bvalid), .m_bready(c_bready),
        .m_araddr(c_araddr), .m_arlen(c_arlen), .m_arsize(c_arsize), .m_arburst(c_arburst),
        .m_arvalid(c_arvalid), .m_arready(c_arready),
        .m_rdata(c_rdata), .m_rresp(c_rresp), .m_rlast(c_rlast), .m_rvalid(c_rvalid), .m_rready(c_rready),
        .n_req_o(), .n_we_o(), .n_addr_o(), .n_wdata_o(), .n_gnt_i(1'b0), .n_done_i(1'b0), .n_rdata_i(32'd0),
        .cpu_rst_o());
    wire [7:0] logic_led = {ddr_diag, memory_ready, blink, cpd_lock, pll_lock, status[3], status[2], status[1]};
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
