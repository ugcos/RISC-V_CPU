// AXI-B1 CPU subsystem (D1 section 2): the T081-final core and cache unchanged, the 32 KiB local RAM
// on its native ports (CoreMark path identical to interactive_top), and one AXI4 master for every
// D access to the SoC windows (ICD 2.2).
// Linux C3 (docs/linux/I_DDR_INTERFACE.md): the master now sits in cpu_mem_router, which also carries I-cache
// misses: local RAM fetches pass through to the RAM I port; with DdrExecEnable, fetches in [IExecBase, IExecLimit)
// go to the AXI master as two 32-bit reads. FENCE.I/FENCE drain also waits for router_idle. All new parameters
// default to off, which keeps the AXI-B1 behaviour.
module cpu_subsys #(
    parameter InitLow = "ram-low.hex", InitHigh = "ram-high.hex",
    parameter bit CACHE_ENABLE = 1,
    parameter bit DdrExecEnable = 0,
    parameter logic [31:0] IExecBase = 0, IExecLimit = 0, DdrCacheBase = 0, DdrCacheLimit = 0,
    parameter bit AtomicA = 0, PrivU = 0,
    // Linux MMU (docs/linux/MMU_DESIGN.md): S privilege and Sv32; the walker may read [PtwBase, PtwLimit). Off by default.
    parameter bit PrivS = 0, MmuSv32 = 0,
    parameter logic [31:0] PtwBase = 0, PtwLimit = 0,
    // Linux D1 (docs/linux/I_DDR_INTERFACE.md section 5): 0x4000_0000-0x4001_FFFF leave through AXI (CLINT at
    // 0x4001_0000), the time CSR follows time_i (CLINT mtime) and the CLINT drives the timer/software interrupts.
    // Off: irq_software_i/irq_timer_i/time_i are ignored (the AXI-B1 wiring).
    parameter bit LinuxMap = 0,
    // NpuWin (Linux+NPU SoC, docs/soc/linux_npu_eth_plan.md 2.3): with LinuxMap, 0x4002_0000-0x4002_FFFF also leaves
    // through AXI (NPU register window). 0 = unchanged.
    parameter bit NpuWin = 0,
    // BurstRead (docs/linux/BURST_DESIGN.md 2.3; 0 = unchanged): I/D cache fills of DDR-window lines are one AXI
    // INCR line burst each (cache_frontend -> cpu_mem_router -> soc_cpu_axi_master).
    parameter bit BurstRead = 0,
    // D-cache capacity in bytes (docs/linux/PERF_NEXT.md B1; 2048 = unchanged). The data arrays stay LUT-RAM.
    parameter integer DCacheBytes = 2048,
    // I-cache capacity in bytes (docs/linux/PERF_NEXT.md 4.3; 16384 = unchanged). The data arrays stay DRM.
    parameter integer ICacheBytes = 16384,
    // BTB tables in LUT-RAM (branch_predictor LutRam); 0 = unchanged.
    parameter bit BtbLutRam = 0,
    // I-cache valid/LRU bits in LUT-RAM (pipelined_icache MetaLutRam); 0 = unchanged.
    parameter bit IMetaLutRam = 0
) (
    input wire clk_i, rst_i, quiesce_i, irq_external_i,
    input wire irq_software_i, irq_timer_i,
    input wire [63:0] time_i,
    output wire quiescent_o, cache_drained_o, trap_o,
    output wire [31:0] trap_cause_o,
    output cpu_types_pkg::retirement_t retire_o [2],
    // observation only (rtl/linux/linux_trace.sv): trap pc/tval and the CPU D port after the MMU
    output wire [31:0] trap_pc_o, trap_tval_o,
    output wire dbg_d_req_o, dbg_d_write_o, output wire [3:0] dbg_d_mask_o, output wire [2:0] dbg_d_owner_o,
    output wire [31:0] dbg_d_addr_o, dbg_d_wdata_o,
    output wire dbg_d_rsp_o, dbg_d_error_o, output wire [2:0] dbg_d_rsp_owner_o, output wire [31:0] dbg_d_rdata_o,
    output wire [3:0] m_awid, output wire [31:0] m_awaddr, output wire [7:0] m_awlen,
    output wire [2:0] m_awsize, output wire [1:0] m_awburst, output wire m_awvalid, input wire m_awready,
    output wire [31:0] m_wdata, output wire [3:0] m_wstrb, output wire m_wlast,
    output wire m_wvalid, input wire m_wready,
    input wire [3:0] m_bid, input wire [1:0] m_bresp, input wire m_bvalid, output wire m_bready,
    output wire [3:0] m_arid, output wire [31:0] m_araddr, output wire [7:0] m_arlen,
    output wire [2:0] m_arsize, output wire [1:0] m_arburst, output wire m_arvalid, input wire m_arready,
    input wire [3:0] m_rid, input wire [31:0] m_rdata, input wire [1:0] m_rresp,
    input wire m_rlast, input wire m_rvalid, output wire m_rready
);
    import cpu_types_pkg::*;
    wire clk = clk_i, rst = rst_i;
    wire iv, ir, iid, ov, orr, oid, dv, dr, dw, dov, dorr, de, fence, fence_ack;
    wire [31:0] ia, da, wd, rd;
    wire [63:0] idata;
    wire [1:0] ie, size;
    wire [3:0] mask;
    wire [2:0] owner, ro;
    logic [63:0] clocks_q;
    always_ff @(posedge clk) begin
        if (rst) clocks_q <= 0;
        else clocks_q <= clocks_q + 1'b1;
    end
    cpu #(.BootPc(32'h80000000), .TrapEntry(32'h80000100), .BtbEntries(64), .RasDepth(8),
        .LoadHandoff(1), .NormalRamBase(32'h80000000), .NormalRamLimit(32'h80007fe0),
        .AtomicA(AtomicA), .PrivU(PrivU), .PrivS(PrivS), .MmuSv32(MmuSv32), .PtwBase(PtwBase), .PtwLimit(PtwLimit),
        .FenceDrainOnly(LinuxMap), .BtbLutRam(BtbLutRam)) u_cpu (
        .clk_i(clk), .rst_i(rst), .quiesce_i(quiesce_i), .quiescent_o(quiescent_o),
        .i_req_valid_o(iv), .i_req_ready_i(ir), .i_req_addr_o(ia), .i_req_id_o(iid),
        .i_rsp_valid_i(ov), .i_rsp_ready_o(orr), .i_rsp_data_i(idata), .i_rsp_error_i(ie), .i_rsp_id_i(oid),
        .d_req_valid_o(dv), .d_req_ready_i(dr), .d_req_addr_o(da), .d_req_data_o(wd),
        .d_req_write_o(dw), .d_req_mask_o(mask), .d_req_size_o(size), .d_req_owner_o(owner),
        .d_rsp_valid_i(dov), .d_rsp_ready_o(dorr), .d_rsp_data_i(rd), .d_rsp_error_i(de), .d_rsp_owner_i(ro),
        .sync_o(fence), .sync_i(fence_ack), .d_drained_i(cache_drained_o), .time_i(LinuxMap ? time_i : clocks_q),
        .irq_software_i(LinuxMap && irq_software_i), .irq_timer_i(LinuxMap && irq_timer_i), .irq_external_i(irq_external_i),
        .retire_o(retire_o), .trap_o(trap_o), .trap_pc_o(trap_pc_o), .trap_cause_o(trap_cause_o), .trap_tval_o(trap_tval_o));
    assign dbg_d_req_o = dv && dr;
    assign dbg_d_write_o = dw;
    assign dbg_d_mask_o = mask;
    assign dbg_d_owner_o = owner;
    assign dbg_d_addr_o = da;
    assign dbg_d_wdata_o = wd;
    assign dbg_d_rsp_o = dov && dorr;
    assign dbg_d_error_o = de;
    assign dbg_d_rsp_owner_o = ro;
    assign dbg_d_rdata_o = rd;
    wire biv, bir, biid, bov, borr, boid, bdv, bdr, bdw, bdov, bdorr, bde, bfence, bfence_ack;
    wire [31:0] bia, bda, bwd, brd;
    wire [63:0] bidata;
    wire [1:0] bie;
    wire [3:0] bmask;
    wire [2:0] bowner, bro;
    wire bib, bdb;                       // BurstRead: the I / D backend request is a line fill burst
    cache_frontend #(.CACHE_ENABLE(CACHE_ENABLE),.StoreBufferEntries(4),.IBytes(ICacheBytes),.DBytes(DCacheBytes),.PostedWriteHit(1),.ClassifyBypass(1),
        .IExecBase(DdrExecEnable ? IExecBase : 32'h0),.IExecLimit(DdrExecEnable ? IExecLimit : 32'h0),
        .DdrCacheBase(DdrCacheBase),.DdrCacheLimit(DdrCacheLimit),.BurstRead(BurstRead),.IMetaLutRam(IMetaLutRam)) u_cache (
        .clk_i(clk),.rst_i(rst),
        .i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
        .i_valid_o(ov),.i_ready_i(orr),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
        .d_valid_i(dv),.d_ready_o(dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),
        .d_mask_i(mask),.d_size_i(size),.d_owner_i(owner),
        .d_valid_o(dov),.d_ready_i(dorr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
        .sync_i(fence),.sync_o(fence_ack),
        .mi_valid_o(biv),.mi_ready_i(bir),.mi_addr_o(bia),.mi_id_o(biid),.mi_burst_o(bib),
        .mi_valid_i(bov),.mi_ready_o(borr),.mi_data_i(bidata),.mi_error_i(bie),.mi_id_i(boid),
        .md_valid_o(bdv),.md_ready_i(bdr),.md_addr_o(bda),.md_data_o(bwd),.md_write_o(bdw),
        .md_mask_o(bmask),.md_owner_o(bowner),.md_burst_o(bdb),
        .md_valid_i(bdov),.md_ready_o(bdorr),.md_data_i(brd),.md_error_i(bde),.md_owner_i(bro),
        .mem_sync_o(bfence),.mem_sync_i(bfence_ack),.drained_o(cache_drained_o));
    // ICD 2.2: SoC windows leave through AXI; everything else stays on the native local RAM path.
    wire axi_select = bda == 32'h80007fe0 || (LinuxMap ? (bda[31:17] == 15'h2000 || (NpuWin && bda[31:16] == 16'h4002)) : bda[31:16] == 16'h4000) ||
        bda[31:30] == 2'b11;
    wire ram_ready, ram_valid, ram_error, ax_ready, ax_valid, ax_error;
    wire [31:0] ram_data, ax_data;
    wire [2:0] ram_owner, ax_owner;
    wire room = !(ram_valid || ax_valid) || bdorr;
    assign bdr = !rst && room && (axi_select ? ax_ready : ram_ready);
    assign bdov = ram_valid || ax_valid;
    assign brd = ax_valid ? ax_data : ram_data;
    assign bde = ax_valid ? ax_error : ram_error;
    assign bro = ax_valid ? ax_owner : ram_owner;
    // I backend: cache_frontend -> router; the router hands local RAM fetches to the RAM I port.
    wire riv, rir, riid, rov, rorr, roid, ram_sync, router_idle;
    wire [31:0] ria;
    wire [63:0] rodata;
    wire [1:0] roe;
    assign bfence_ack = ram_sync && router_idle;   // section 7: Drain->Maintain also needs the AXI side idle
    pango_exec_ram #(.Bytes(32768), .Base(32'h80000000), .InitLow(InitLow), .InitHigh(InitHigh)) u_ram (
        .clk_i(clk), .rst_i(rst), .i_valid_i(riv && !rst), .i_ready_o(rir), .i_addr_i(ria), .i_id_i(riid),
        .i_valid_o(rov), .i_ready_i(rorr), .i_data_o(rodata), .i_error_o(roe), .i_id_o(roid),
        .d_valid_i(bdv && !rst && !axi_select && room), .d_ready_o(ram_ready),
        .d_addr_i(bda), .d_data_i(bwd), .d_write_i(bdw), .d_mask_i(bmask), .d_owner_i(bowner),
        .d_valid_o(ram_valid), .d_ready_i(bdorr), .d_data_o(ram_data), .d_error_o(ram_error), .d_owner_o(ram_owner),
        .sync_i(bfence), .sync_o(ram_sync));
    cpu_mem_router #(.DdrExecEnable(DdrExecEnable), .BurstRead(BurstRead), .RamBase(32'h80000000), .RamLimit(32'h80008000),
        .IExecBase(IExecBase), .IExecLimit(IExecLimit)) u_router (
        .clk_i(clk), .rst_i(rst),
        .ui_valid_i(biv), .ui_ready_o(bir), .ui_addr_i(bia), .ui_id_i(biid), .ui_burst_i(bib),
        .ui_valid_o(bov), .ui_ready_i(borr), .ui_data_o(bidata), .ui_error_o(bie), .ui_id_o(boid),
        .ri_valid_o(riv), .ri_ready_i(rir), .ri_addr_o(ria), .ri_id_o(riid),
        .ri_valid_i(rov), .ri_ready_o(rorr), .ri_data_i(rodata), .ri_error_i(roe), .ri_id_i(roid),
        .d_valid_i(bdv && !rst && axi_select && room), .d_ready_o(ax_ready),
        .d_addr_i(bda), .d_data_i(bwd), .d_write_i(bdw), .d_mask_i(bmask), .d_owner_i(bowner), .d_burst_i(bdb),
        .d_valid_o(ax_valid), .d_ready_i(bdorr), .d_data_o(ax_data), .d_error_o(ax_error), .d_owner_o(ax_owner),
        .idle_o(router_idle),
        .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awsize(m_awsize), .m_awburst(m_awburst),
        .m_awvalid(m_awvalid), .m_awready(m_awready),
        .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
        .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready),
        .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arsize(m_arsize), .m_arburst(m_arburst),
        .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rid(m_rid), .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast), .m_rvalid(m_rvalid), .m_rready(m_rready));
`ifndef SYNTHESIS
    always @(posedge clk) if (!rst && ram_valid && ax_valid) $fatal(1, "CPU_SUBSYS_TWO_RESPONSES");
    always @(posedge clk) if (!rst && bdv && bdb && !axi_select) $fatal(1, "CPU_SUBSYS_D_BURST_NOT_AXI");
`endif
endmodule
