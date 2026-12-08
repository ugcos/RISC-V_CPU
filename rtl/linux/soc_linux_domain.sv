// Linux SoC CPU clock domain (Linux D1, docs/linux/I_DDR_INTERFACE.md section 5). Derived from
// rtl/soc/soc_cpu_domain.sv without bench_control/bench_io/HDMI and without the NPU control bridge:
//   cpu_subsys (DDR fetch, AtomicA, PrivU, LinuxMap) -> soc_axi_fabric (LinuxMap)
//     L0 CLINT     0x4001_0000-0x4001_BFFF  (msip/mtip -> CPU, mtime -> time CSR)
//     L1 UART      0x4000_2000-0x4000_2FFF  (16550 subset on the board UART pins)
//     L2 soc_ctrl  0x4000_B000-0x4000_B0FF  (SoC ID, DDR window size, DDR ready)
//     DDR window   0xC000_0000 + DdrBytes   (soc_ddr_bridge into the HMIC core clock domain)
// The CPU stays in reset until the DDR is ready (and while KEY0 is held). Local RAM 0x8000_0000 (32 KiB) holds
// the boot firmware (InitLow/InitHigh). DdrExecBytes is the executable/D-cacheable window from 0xC000_0000;
// 256 MiB is provisional until the D3 board capacity/alias test.
module soc_linux_domain #(
    parameter InitLow = "ram-low.hex", InitHigh = "ram-high.hex",
    parameter logic [31:0] DdrBytes = 32'h40000000,
    parameter logic [31:0] DdrExecBytes = 32'h10000000,
    parameter integer ClintTickDivider = 1,
    parameter integer ClockHz = 100000000,
    parameter integer DebounceCycles = 1000000,
    parameter integer LedCycles = 50000000,
    // Linux MMU: S privilege + Sv32 (page tables in the DDR executable window). 0 = the NOMMU SoC.
    parameter bit Mmu = 0,
    // Debug trace (rtl/linux/linux_trace.sv, docs/linux/MMU_TRACE.md), observation only; 0 = not built.
    // TraceWin*/TracePc* are the cold-reset filter windows, TraceAddrBits the ring depth (log2).
    parameter bit Trace = 0,
    // DDR bridge one-line read buffer (docs/linux/MMU_PERF.md P2); 0 = unchanged.
    parameter bit DdrLineBuf = 0,
    // AXI INCR line bursts for cache fills (docs/linux/BURST_DESIGN.md); 0 = unchanged.
    parameter bit DdrBurst = 0,
    // D-cache capacity (docs/linux/PERF_NEXT.md B1); 2048 = unchanged.
    parameter integer DCacheBytes = 2048,
    // I-cache capacity (docs/linux/PERF_NEXT.md 4.3); 16384 = unchanged.
    parameter integer ICacheBytes = 16384,
    // BTB tables in LUT-RAM (branch_predictor LutRam); 0 = unchanged.
    parameter bit BtbLutRam = 0,
    // I-cache valid/LRU bits in LUT-RAM (pipelined_icache MetaLutRam); 0 = unchanged.
    parameter bit IMetaLutRam = 0,
    // NPU register window 0x4002_0000-0x4002_FFFF on Lite port 1 (docs/soc/linux_npu_eth_plan.md 2.3); 0 = unchanged.
    parameter bit Npu = 0,
    // console UART FIFO depths (uart16550_lite); 16/16 = unchanged
    parameter integer UartTxDepth = 16, UartRxDepth = 16,
    parameter integer TraceAddrBits = 11,
    parameter logic [31:0] TraceWinLo = 32'h0, TraceWinHi = 32'h0, TracePcLo = 32'h0, TracePcHi = 32'h0
) (
    input wire clk27_i,
    input wire key_reset_n_i,           // KEY0: hold to reset the CPU (re-run the boot firmware)
    input wire uart_rx_i,
    output wire uart_tx_o,
    output wire [3:0] status_o,         // {uart activity, cpu running, heartbeat, pll locked}
    // DDR (core clock) side
    input wire core_clk_i, core_rst_n_i,
    input wire mem_ready_i,             // level, core domain
    output wire [31:0] m_awaddr, output wire [7:0] m_awlen, output wire [2:0] m_awsize,
    output wire [1:0] m_awburst, output wire m_awvalid, input wire m_awready,
    output wire [255:0] m_wdata, output wire [31:0] m_wstrb, output wire m_wlast,
    output wire m_wvalid, input wire m_wready,
    input wire [1:0] m_bresp, input wire m_bvalid, output wire m_bready,
    output wire [31:0] m_araddr, output wire [7:0] m_arlen, output wire [2:0] m_arsize,
    output wire [1:0] m_arburst, output wire m_arvalid, input wire m_arready,
    input wire [255:0] m_rdata, input wire [1:0] m_rresp, input wire m_rlast,
    input wire m_rvalid, output wire m_rready,
    // Npu = 1: NPU register bus (core clock side of v5_soc_bridge, docs/soc/linux_npu_eth_plan.md 2.3); tie off when 0
    output wire n_req_o, n_we_o, output wire [15:0] n_addr_o, output wire [31:0] n_wdata_o,
    input wire n_gnt_i, n_done_i, input wire [31:0] n_rdata_i,
    output wire cpu_rst_o               // CPU reset level (CPU clock domain)
);
    import cpu_types_pkg::*;
    localparam logic [31:0] DdrBase = 32'hC0000000;
    // D-cacheable DDR window end: the D-cache (DdrCacheLimit) and the DDR bridge line buffer use the same value.
    // It happens to equal the executable window here; the two are separate parameters of cpu_subsys.
    localparam logic [31:0] DdrCacheLimit = DdrBase + DdrExecBytes;
    wire clk, locked;
    pango_clock100 u_clock (.clk_i(clk27_i), .rst_i(1'b0), .clk_o(clk), .locked_o(locked));
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] cold_q = 3'b111;
    always_ff @(posedge clk or negedge locked) begin
        if (!locked) cold_q <= '1;
        else cold_q <= {cold_q[1:0], 1'b0};
    end
    wire cold_reset = cold_q[2];
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [1:0] mem_ready_q;
    always_ff @(posedge clk) begin
        if (cold_reset) mem_ready_q <= 0;
        else mem_ready_q <= {mem_ready_q[0], mem_ready_i};
    end
    wire mem_ready_sync = mem_ready_q[1];
    // KEY0 (active low): synchronised and debounced; held = CPU reset
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [1:0] key_q;
    logic key_down_q;
    integer key_cnt_q;
    always_ff @(posedge clk) begin
        if (cold_reset) begin key_q <= 2'b11; key_down_q <= 0; key_cnt_q <= 0; end
        else begin
            key_q <= {key_q[0], key_reset_n_i};
            if (!key_q[1] == key_down_q) key_cnt_q <= 0;
            else if (key_cnt_q >= DebounceCycles - 1) begin key_down_q <= !key_q[1]; key_cnt_q <= 0; end
            else key_cnt_q <= key_cnt_q + 1;
        end
    end
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] cpu_reset_q;
    always_ff @(posedge clk or posedge cold_reset) begin
        if (cold_reset) cpu_reset_q <= '1;
        else if (!mem_ready_sync || key_down_q) cpu_reset_q <= '1;
        else cpu_reset_q <= {cpu_reset_q[1:0], 1'b0};
    end
    wire rst = cpu_reset_q[2];
    // ---------------- CPU subsystem and fabric ----------------
    wire msip, mtip;
    wire [63:0] mtime;
    wire retirement_t retired [2];
    wire cpu_trap, quiet, cache_drained;
    wire [31:0] trap_cause, trap_pc, trap_tval;
    wire dbg_d_req, dbg_d_write, dbg_d_rsp, dbg_d_error;
    wire [3:0] dbg_d_mask;
    wire [2:0] dbg_d_owner, dbg_d_rsp_owner;
    wire [31:0] dbg_d_addr, dbg_d_wdata, dbg_d_rdata;
    wire [3:0] c_awid, c_bid, c_arid, c_rid;
    wire [31:0] c_awaddr, c_wdata, c_araddr, c_rdata;
    wire [7:0] c_awlen, c_arlen;
    wire [2:0] c_awsize, c_arsize;
    wire [1:0] c_awburst, c_arburst, c_bresp, c_rresp;
    wire [3:0] c_wstrb;
    wire c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready;
    wire c_arvalid, c_arready, c_rlast, c_rvalid, c_rready;
    cpu_subsys #(.InitLow(InitLow), .InitHigh(InitHigh), .CACHE_ENABLE(1), .DdrExecEnable(1),
        .IExecBase(DdrBase), .IExecLimit(DdrBase + DdrExecBytes), .DdrCacheBase(DdrBase), .DdrCacheLimit(DdrCacheLimit),
        .AtomicA(1), .PrivU(1), .LinuxMap(1), .NpuWin(Npu), .PrivS(Mmu), .MmuSv32(Mmu), .PtwBase(DdrBase),
        .PtwLimit(DdrBase + DdrExecBytes), .BurstRead(DdrBurst), .DCacheBytes(DCacheBytes), .ICacheBytes(ICacheBytes), .BtbLutRam(BtbLutRam), .IMetaLutRam(IMetaLutRam)) u_ss (
        .clk_i(clk), .rst_i(rst), .quiesce_i(1'b0), .irq_external_i(1'b0),
        .irq_software_i(msip), .irq_timer_i(mtip), .time_i(mtime),
        .quiescent_o(quiet), .cache_drained_o(cache_drained), .trap_o(cpu_trap), .trap_cause_o(trap_cause),
        .retire_o(retired), .trap_pc_o(trap_pc), .trap_tval_o(trap_tval),
        .dbg_d_req_o(dbg_d_req), .dbg_d_write_o(dbg_d_write), .dbg_d_mask_o(dbg_d_mask), .dbg_d_owner_o(dbg_d_owner),
        .dbg_d_addr_o(dbg_d_addr), .dbg_d_wdata_o(dbg_d_wdata), .dbg_d_rsp_o(dbg_d_rsp), .dbg_d_error_o(dbg_d_error),
        .dbg_d_rsp_owner_o(dbg_d_rsp_owner), .dbg_d_rdata_o(dbg_d_rdata),
        .m_awid(c_awid), .m_awaddr(c_awaddr), .m_awlen(c_awlen), .m_awsize(c_awsize), .m_awburst(c_awburst),
        .m_awvalid(c_awvalid), .m_awready(c_awready),
        .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wlast(c_wlast), .m_wvalid(c_wvalid), .m_wready(c_wready),
        .m_bid(c_bid), .m_bresp(c_bresp), .m_bvalid(c_bvalid), .m_bready(c_bready),
        .m_arid(c_arid), .m_araddr(c_araddr), .m_arlen(c_arlen), .m_arsize(c_arsize), .m_arburst(c_arburst),
        .m_arvalid(c_arvalid), .m_arready(c_arready),
        .m_rid(c_rid), .m_rdata(c_rdata), .m_rresp(c_rresp), .m_rlast(c_rlast), .m_rvalid(c_rvalid), .m_rready(c_rready));
    wire [95:0] l_awaddr, l_wdata, l_araddr, l_rdata;
    wire [11:0] l_wstrb;
    wire [5:0] l_bresp, l_rresp;
    wire [2:0] l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;
    wire [3:0] d_awid, d_bid, d_arid, d_rid;
    wire [31:0] d_awaddr, d_wdata, d_araddr, d_rdata;
    wire [7:0] d_awlen, d_arlen;
    wire [2:0] d_awsize, d_arsize;
    wire [1:0] d_awburst, d_arburst, d_bresp, d_rresp;
    wire [3:0] d_wstrb;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    soc_axi_fabric #(.LinuxMap(1), .BurstRead(DdrBurst), .NpuWin(Npu)) u_fab (
        .clk_i(clk), .rst_i(rst),
        .s_awid(c_awid), .s_awaddr(c_awaddr), .s_awlen(c_awlen), .s_awsize(c_awsize), .s_awburst(c_awburst),
        .s_awvalid(c_awvalid), .s_awready(c_awready),
        .s_wdata(c_wdata), .s_wstrb(c_wstrb), .s_wlast(c_wlast), .s_wvalid(c_wvalid), .s_wready(c_wready),
        .s_bid(c_bid), .s_bresp(c_bresp), .s_bvalid(c_bvalid), .s_bready(c_bready),
        .s_arid(c_arid), .s_araddr(c_araddr), .s_arlen(c_arlen), .s_arsize(c_arsize), .s_arburst(c_arburst),
        .s_arvalid(c_arvalid), .s_arready(c_arready),
        .s_rid(c_rid), .s_rdata(c_rdata), .s_rresp(c_rresp), .s_rlast(c_rlast), .s_rvalid(c_rvalid), .s_rready(c_rready),
        .l_awaddr(l_awaddr), .l_awvalid(l_awvalid), .l_awready(l_awready),
        .l_wdata(l_wdata), .l_wstrb(l_wstrb), .l_wvalid(l_wvalid), .l_wready(l_wready),
        .l_bresp(l_bresp), .l_bvalid(l_bvalid), .l_bready(l_bready),
        .l_araddr(l_araddr), .l_arvalid(l_arvalid), .l_arready(l_arready),
        .l_rdata(l_rdata), .l_rresp(l_rresp), .l_rvalid(l_rvalid), .l_rready(l_rready),
        .d_awid(d_awid), .d_awaddr(d_awaddr), .d_awlen(d_awlen), .d_awsize(d_awsize), .d_awburst(d_awburst),
        .d_awvalid(d_awvalid), .d_awready(d_awready),
        .d_wdata(d_wdata), .d_wstrb(d_wstrb), .d_wlast(d_wlast), .d_wvalid(d_wvalid), .d_wready(d_wready),
        .d_bid(d_bid), .d_bresp(d_bresp), .d_bvalid(d_bvalid), .d_bready(d_bready),
        .d_arid(d_arid), .d_araddr(d_araddr), .d_arlen(d_arlen), .d_arsize(d_arsize), .d_arburst(d_arburst),
        .d_arvalid(d_arvalid), .d_arready(d_arready),
        .d_rid(d_rid), .d_rdata(d_rdata), .d_rresp(d_rresp), .d_rlast(d_rlast), .d_rvalid(d_rvalid), .d_rready(d_rready));
    // ---------------- L0: CLINT ----------------
    clint #(.TickDivider(ClintTickDivider)) u_clint (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[31:0]), .s_awvalid(l_awvalid[0]), .s_awready(l_awready[0]),
        .s_wdata(l_wdata[31:0]), .s_wstrb(l_wstrb[3:0]), .s_wvalid(l_wvalid[0]), .s_wready(l_wready[0]),
        .s_bresp(l_bresp[1:0]), .s_bvalid(l_bvalid[0]), .s_bready(l_bready[0]),
        .s_araddr(l_araddr[31:0]), .s_arvalid(l_arvalid[0]), .s_arready(l_arready[0]),
        .s_rdata(l_rdata[31:0]), .s_rresp(l_rresp[1:0]), .s_rvalid(l_rvalid[0]), .s_rready(l_rready[0]),
        .msip_o(msip), .mtip_o(mtip), .time_o(mtime));
    // ---------------- L1: UART (0x4000_2000) and, with Npu, the NPU window (0x4002_0000) ----------------
    // The fabric drives one Lite transaction at a time with a held address (addr_q on both l_awaddr and l_araddr),
    // so bit 17 of that address selects the slave for the whole transaction.
    wire uart_irq;
    wire l1_npu = Npu && l_araddr[49];
    wire u_awready, u_wready, u_bvalid, u_arready, u_rvalid, p_awready, p_wready, p_bvalid, p_arready, p_rvalid;
    wire [1:0] u_bresp, u_rresp, p_bresp, p_rresp;
    wire [31:0] u_rdata, p_rdata;
    assign l_awready[1] = l1_npu ? p_awready : u_awready;
    assign l_wready[1] = l1_npu ? p_wready : u_wready;
    assign l_bvalid[1] = l1_npu ? p_bvalid : u_bvalid;
    assign l_bresp[3:2] = l1_npu ? p_bresp : u_bresp;
    assign l_arready[1] = l1_npu ? p_arready : u_arready;
    assign l_rvalid[1] = l1_npu ? p_rvalid : u_rvalid;
    assign l_rresp[3:2] = l1_npu ? p_rresp : u_rresp;
    assign l_rdata[63:32] = l1_npu ? p_rdata : u_rdata;
    uart16550_lite #(.ClockHz(ClockHz), .TxDepth(UartTxDepth), .RxDepth(UartRxDepth)) u_uart (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[63:32]), .s_awvalid(l_awvalid[1] && !l1_npu), .s_awready(u_awready),
        .s_wdata(l_wdata[63:32]), .s_wstrb(l_wstrb[7:4]), .s_wvalid(l_wvalid[1] && !l1_npu), .s_wready(u_wready),
        .s_bresp(u_bresp), .s_bvalid(u_bvalid), .s_bready(l_bready[1] && !l1_npu),
        .s_araddr(l_araddr[63:32]), .s_arvalid(l_arvalid[1] && !l1_npu), .s_arready(u_arready),
        .s_rdata(u_rdata), .s_rresp(u_rresp), .s_rvalid(u_rvalid), .s_rready(l_rready[1] && !l1_npu),
        .rx_i(uart_rx_i), .tx_o(uart_tx_o), .irq_o(uart_irq));
    if (Npu) begin : g_npu
        // AXI-B1 path (rtl/soc/soc_cpu_domain.sv): AXI-Lite -> native request -> v5_soc_bridge CDC to the NPU register bus
        wire nb_req, nb_ready, nb_write, nb_valid, nb_rsp_ready, nb_error;
        wire [31:0] nb_addr, nb_wdata, nb_data;
        wire [3:0] nb_mask;
        wire [2:0] nb_owner_req, nb_owner;
        soc_axil_native u_npu_s (.clk_i(clk), .rst_i(rst),
            .s_awaddr(l_awaddr[63:32]), .s_awvalid(l_awvalid[1] && l1_npu), .s_awready(p_awready),
            .s_wdata(l_wdata[63:32]), .s_wstrb(l_wstrb[7:4]), .s_wvalid(l_wvalid[1] && l1_npu), .s_wready(p_wready),
            .s_bresp(p_bresp), .s_bvalid(p_bvalid), .s_bready(l_bready[1] && l1_npu),
            .s_araddr(l_araddr[63:32]), .s_arvalid(l_arvalid[1] && l1_npu), .s_arready(p_arready),
            .s_rdata(p_rdata), .s_rresp(p_rresp), .s_rvalid(p_rvalid), .s_rready(l_rready[1] && l1_npu),
            .n_valid_o(nb_req), .n_ready_i(nb_ready), .n_addr_o(nb_addr), .n_data_o(nb_wdata),
            .n_write_o(nb_write), .n_mask_o(nb_mask), .n_owner_o(nb_owner_req),
            .n_valid_i(nb_valid), .n_ready_o(nb_rsp_ready), .n_data_i(nb_data), .n_error_i(nb_error));
        v5_soc_bridge #(.WIN_BASE(32'h40020000), .WIN_LIMIT(32'h40030000), .WR_EXT(1)) u_bridge (
            .clk_c(clk), .rst_c(rst),
            .req_valid(nb_req), .req_ready(nb_ready), .req_addr(nb_addr), .req_data(nb_wdata), .req_write(nb_write),
            .req_mask(nb_mask), .req_owner(nb_owner_req),
            .rsp_valid(nb_valid), .rsp_ready(nb_rsp_ready), .rsp_data(nb_data), .rsp_error(nb_error),
            .rsp_owner(nb_owner), .busy(),
            .clk_n(core_clk_i), .rst_n_n(core_rst_n_i),
            .n_req(n_req_o), .n_we(n_we_o), .n_addr(n_addr_o), .n_wdata(n_wdata_o),
            .n_gnt(n_gnt_i), .n_done(n_done_i), .n_rdata(n_rdata_i));
    end else begin : g_no_npu
        assign p_awready = 0, p_wready = 0, p_bvalid = 0, p_bresp = 0, p_arready = 0, p_rvalid = 0, p_rresp = 0, p_rdata = 0;
        assign n_req_o = 0, n_we_o = 0, n_addr_o = 0, n_wdata_o = 0;
    end
    // CPU reset level for the NPU domain (OWNER auto-release), synchronised there
    assign cpu_rst_o = rst;
    // ---------------- L2: soc_ctrl ----------------
    wire ctrl_irq;
    wire dbg_we;
    wire [7:0] dbg_waddr, dbg_raddr;
    wire [31:0] dbg_wdata, dbg_rdata;
    soc_ctrl #(.DdrBase(DdrBase), .DdrBytes(DdrBytes), .DebugPort(Trace)) u_ctrl (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[95:64]), .s_awvalid(l_awvalid[2]), .s_awready(l_awready[2]),
        .s_wdata(l_wdata[95:64]), .s_wstrb(l_wstrb[11:8]), .s_wvalid(l_wvalid[2]), .s_wready(l_wready[2]),
        .s_bresp(l_bresp[5:4]), .s_bvalid(l_bvalid[2]), .s_bready(l_bready[2]),
        .s_araddr(l_araddr[95:64]), .s_arvalid(l_arvalid[2]), .s_arready(l_arready[2]),
        .s_rdata(l_rdata[95:64]), .s_rresp(l_rresp[5:4]), .s_rvalid(l_rvalid[2]), .s_rready(l_rready[2]),
        .npu_done_i(1'b0), .ddr_ready_i(mem_ready_sync), .irq_o(ctrl_irq),
        .dbg_we_o(dbg_we), .dbg_waddr_o(dbg_waddr), .dbg_raddr_o(dbg_raddr), .dbg_wdata_o(dbg_wdata),
        .dbg_rdata_i(dbg_rdata));
    // ---------------- debug trace (Trace = 1 only; cold reset, survives KEY0) ----------------
    if (Trace) begin : g_trace
        linux_trace #(.AddrBits(TraceAddrBits), .DefWinLo(TraceWinLo), .DefWinHi(TraceWinHi),
            .DefPcLo(TracePcLo), .DefPcHi(TracePcHi)) u_trace (
            .clk_i(clk), .cold_rst_i(cold_reset), .cpu_rst_i(rst),
            .retire_i(retired), .trap_i(cpu_trap), .trap_pc_i(trap_pc), .trap_cause_i(trap_cause), .trap_tval_i(trap_tval),
            .d_req_i(dbg_d_req), .d_write_i(dbg_d_write), .d_mask_i(dbg_d_mask), .d_owner_i(dbg_d_owner),
            .d_addr_i(dbg_d_addr), .d_wdata_i(dbg_d_wdata),
            .d_rsp_i(dbg_d_rsp), .d_error_i(dbg_d_error), .d_rsp_owner_i(dbg_d_rsp_owner), .d_rdata_i(dbg_d_rdata),
            .aw_fire_i(c_awvalid && c_awready), .w_fire_i(c_wvalid && c_wready), .b_fire_i(c_bvalid && c_bready),
            .ar_fire_i(c_arvalid && c_arready), .r_fire_i(c_rvalid && c_rready),
            .awaddr_i(c_awaddr), .wdata_i(c_wdata), .araddr_i(c_araddr), .rdata_i(c_rdata), .wstrb_i(c_wstrb),
            .awid_i(c_awid), .arid_i(c_arid), .bresp_i(c_bresp), .rresp_i(c_rresp),
            .reg_we_i(dbg_we), .reg_waddr_i(dbg_waddr), .reg_wdata_i(dbg_wdata),
            .reg_raddr_i(dbg_raddr), .reg_rdata_o(dbg_rdata));
    end else begin : g_no_trace
        assign dbg_rdata = 0;
    end
    // ---------------- DDR window ----------------
    soc_ddr_bridge #(.Base(DdrBase), .DdrBytes(DdrBytes), .LineBuf(DdrLineBuf), .BurstRead(DdrBurst),
        .LineBufLimit(DdrCacheLimit)) u_ddr (
        .clk_c(clk), .rst_c(rst),
        .s_awid(d_awid), .s_awaddr(d_awaddr), .s_awlen(d_awlen), .s_awsize(d_awsize), .s_awburst(d_awburst),
        .s_awvalid(d_awvalid), .s_awready(d_awready),
        .s_wdata(d_wdata), .s_wstrb(d_wstrb), .s_wlast(d_wlast), .s_wvalid(d_wvalid), .s_wready(d_wready),
        .s_bid(d_bid), .s_bresp(d_bresp), .s_bvalid(d_bvalid), .s_bready(d_bready),
        .s_arid(d_arid), .s_araddr(d_araddr), .s_arlen(d_arlen), .s_arsize(d_arsize), .s_arburst(d_arburst),
        .s_arvalid(d_arvalid), .s_arready(d_arready),
        .s_rid(d_rid), .s_rdata(d_rdata), .s_rresp(d_rresp), .s_rlast(d_rlast), .s_rvalid(d_rvalid), .s_rready(d_rready),
        .clk_n(core_clk_i), .rst_n_n(core_rst_n_i), .mem_ready_n(mem_ready_i),
        .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awsize(m_awsize), .m_awburst(m_awburst),
        .m_awvalid(m_awvalid), .m_awready(m_awready),
        .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
        .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready),
        .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arsize(m_arsize), .m_arburst(m_arburst),
        .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast), .m_rvalid(m_rvalid), .m_rready(m_rready));
    // ---------------- status ----------------
    logic heartbeat_q;
    integer beat_q;
    logic [22:0] tx_act_q;
    always_ff @(posedge clk) begin
        if (cold_reset) begin heartbeat_q <= 0; beat_q <= 0; tx_act_q <= 0; end
        else begin
            if (beat_q >= LedCycles - 1) begin beat_q <= 0; heartbeat_q <= !heartbeat_q; end
            else beat_q <= beat_q + 1;
            if (!uart_tx_o) tx_act_q <= '1; else if (tx_act_q != 0) tx_act_q <= tx_act_q - 1'b1;
        end
    end
    assign status_o = {tx_act_q != 0, !rst, heartbeat_q, locked};
endmodule
