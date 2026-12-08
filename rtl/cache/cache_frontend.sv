// T077 store-buffer candidate copy of 20261019-icache-pipeline-v1/rtl/cache_frontend.sv: optional
// store_buffer on the CPU D input (StoreBufferEntries=0 keeps the original wiring) and drained_o.
// Native I64/D32 cache boundary. Backing interfaces retain their original IDs.
// Maintenance is blocking and registered; an accepted store is never replayed.
module cache_frontend #(
    parameter bit CACHE_ENABLE = 1, IEnable = 1, DEnable = 1,
    parameter bit IBypass = 0, DBypass = 0,
    parameter integer IBytes = 4096, DBytes = 2048,
    parameter logic [31:0] RamBase = 32'h80000000, RamLimit = 32'h80007fe0,
    parameter logic [31:0] UncachedBase = 0, UncachedLimit = 0,
    // Linux C2: second executable / D-cacheable windows, passed to cache_frontend_native (Limit = 0: off).
    parameter logic [31:0] IExecBase = 0, IExecLimit = 0, DdrCacheBase = 0, DdrCacheLimit = 0,
    parameter integer StoreBufferEntries = 0,
    // T081-A2: posted cached write hits for store-buffer drains (0 = original blocking write-through).
    parameter bit PostedWriteHit = 0,
    // T081-A2b: FastHit and cache-CSR decode classify the raw CPU request (equivalent, see cache_frontend_native).
    parameter bit ClassifyBypass = 0,
    // BurstRead (docs/linux/BURST_DESIGN.md 2.1): see cache_frontend_native; 0 = unchanged.
    parameter bit BurstRead = 0,
    parameter bit IMetaLutRam = 0           // I-cache valid/LRU in LUT-RAM; 0 = unchanged
) (
    input wire clk_i, rst_i,
    input wire i_valid_i, output wire i_ready_o,
    input wire [31:0] i_addr_i, input wire i_id_i,
    output wire i_valid_o, input wire i_ready_i,
    output wire [63:0] i_data_o, output wire [1:0] i_error_o, output wire i_id_o,
    input wire d_valid_i, output wire d_ready_o,
    input wire [31:0] d_addr_i, d_data_i, input wire d_write_i,
    input wire [3:0] d_mask_i, input wire [1:0] d_size_i, input wire [2:0] d_owner_i,
    output wire d_valid_o, input wire d_ready_i,
    output wire [31:0] d_data_o, output wire d_error_o, output wire [2:0] d_owner_o,
    input wire sync_i, output wire sync_o,
    output wire mi_valid_o, input wire mi_ready_i,
    output wire [31:0] mi_addr_o, output wire mi_id_o, output wire mi_burst_o,
    input wire mi_valid_i, output wire mi_ready_o,
    input wire [63:0] mi_data_i, input wire [1:0] mi_error_i, input wire mi_id_i,
    output wire md_valid_o, input wire md_ready_i,
    output wire [31:0] md_addr_o, md_data_o, output wire md_write_o,
    output wire [3:0] md_mask_o, output wire [2:0] md_owner_o, output wire md_burst_o,
    input wire md_valid_i, output wire md_ready_o,
    input wire [31:0] md_data_i, input wire md_error_i, input wire [2:0] md_owner_i,
    output wire mem_sync_o, input wire mem_sync_i,
    output wire drained_o
);
// APPROVED WIRING ISOLATION ONLY; not production or an optimized cache.
    // T077: s_* is the CPU D port after the store buffer.
    wire s_d_valid_i, s_d_ready_o, s_d_write_i, s_d_valid_o, s_d_ready_i, s_d_error_o, s_sync_i;
    wire [31:0] s_d_addr_i, s_d_data_i, s_d_data_o;
    wire [3:0] s_d_mask_i;
    wire [1:0] s_d_size_i;
    wire [2:0] s_d_owner_i, s_d_owner_o;
    // T081-A2: drained_o = all_committed_writes_drained (SB empty and no posted write awaiting its backend ack).
    wire s_d_drain, sb_drained, c_posted_pending, s_sb_empty;
    store_buffer #(.Entries(StoreBufferEntries),.Base(RamBase),.Limit(RamLimit)) u_store_buffer (
        .clk_i(clk_i),.rst_i(rst_i),
        .u_valid_i(d_valid_i),.u_ready_o(d_ready_o),.u_addr_i(d_addr_i),.u_data_i(d_data_i),.u_write_i(d_write_i),
        .u_mask_i(d_mask_i),.u_size_i(d_size_i),.u_owner_i(d_owner_i),
        .u_valid_o(d_valid_o),.u_ready_i(d_ready_i),.u_data_o(d_data_o),.u_error_o(d_error_o),.u_owner_o(d_owner_o),
        .n_valid_o(s_d_valid_i),.n_ready_i(s_d_ready_o),.n_addr_o(s_d_addr_i),.n_data_o(s_d_data_i),.n_write_o(s_d_write_i),
        .n_mask_o(s_d_mask_i),.n_size_o(s_d_size_i),.n_owner_o(s_d_owner_i),
        .n_valid_i(s_d_valid_o),.n_ready_o(s_d_ready_i),.n_data_i(s_d_data_o),.n_error_i(s_d_error_o),.n_owner_i(s_d_owner_o),
        .drained_o(sb_drained),.n_drain_o(s_d_drain),.n_empty_o(s_sb_empty));
    assign drained_o = sb_drained && !c_posted_pending;
    // Synchronization (FENCE/FENCE.I maintenance) starts only after every buffered store drained.
    assign s_sync_i = sync_i && drained_o;
    wire c_i_ready_o;
    wire c_mi_valid_o;
    wire [31:0] c_mi_addr_o;
    wire c_mi_id_o, c_mi_burst_o, c_md_burst_o;
    wire c_i_valid_o;
    wire c_mi_ready_o;
    wire [63:0] c_i_data_o;
    wire [1:0] c_i_error_o;
    wire c_i_id_o;
    wire c_d_ready_o;
    wire c_md_valid_o;
    wire [31:0] c_md_addr_o;
    wire [31:0] c_md_data_o;
    wire c_md_write_o;
    wire [3:0] c_md_mask_o;
    wire [2:0] c_md_owner_o;
    wire c_d_valid_o;
    wire c_md_ready_o;
    wire [31:0] c_d_data_o;
    wire c_d_error_o;
    wire [2:0] c_d_owner_o;
    wire c_mem_sync_o;
    wire c_sync_o;
    cache_frontend_native #(.CACHE_ENABLE(CACHE_ENABLE),.IEnable(IEnable),.DEnable(DEnable),.IBytes(IBytes),.DBytes(DBytes),.RamBase(RamBase),.RamLimit(RamLimit),.UncachedBase(UncachedBase),.UncachedLimit(UncachedLimit),.IExecBase(IExecBase),.IExecLimit(IExecLimit),.DdrCacheBase(DdrCacheBase),.DdrCacheLimit(DdrCacheLimit),.PostedWriteHit(PostedWriteHit),.ClassifyBypass(ClassifyBypass),.BurstRead(BurstRead),.IMetaLutRam(IMetaLutRam)) u_native (
        .clk_i(clk_i),
        .rst_i(rst_i),
        .i_valid_i(IBypass ? 1'b0 : i_valid_i),
        .i_ready_o(c_i_ready_o),
        .i_addr_i(i_addr_i),
        .i_id_i(i_id_i),
        .i_valid_o(c_i_valid_o),
        .i_ready_i(IBypass ? 1'b1 : i_ready_i),
        .i_data_o(c_i_data_o),
        .i_error_o(c_i_error_o),
        .i_id_o(c_i_id_o),
        .d_valid_i(DBypass ? 1'b0 : s_d_valid_i),
        .d_ready_o(c_d_ready_o),
        .d_addr_i(s_d_addr_i),
        .d_data_i(s_d_data_i),
        .d_write_i(s_d_write_i),
        .d_mask_i(s_d_mask_i),
        .d_size_i(s_d_size_i),
        .d_owner_i(s_d_owner_i),
        .d_valid_o(c_d_valid_o),
        .d_ready_i(DBypass ? 1'b1 : s_d_ready_i),
        .d_data_o(c_d_data_o),
        .d_error_o(c_d_error_o),
        .d_owner_o(c_d_owner_o),
        .sync_i(s_sync_i),
        .sync_o(c_sync_o),
        .mi_valid_o(c_mi_valid_o),
        .mi_ready_i(IBypass ? 1'b1 : mi_ready_i),
        .mi_addr_o(c_mi_addr_o),
        .mi_id_o(c_mi_id_o),
        .mi_burst_o(c_mi_burst_o),
        .mi_valid_i(IBypass ? 1'b0 : mi_valid_i),
        .mi_ready_o(c_mi_ready_o),
        .mi_data_i(mi_data_i),
        .mi_error_i(mi_error_i),
        .mi_id_i(mi_id_i),
        .md_valid_o(c_md_valid_o),
        .md_ready_i(DBypass ? 1'b1 : md_ready_i),
        .md_addr_o(c_md_addr_o),
        .md_data_o(c_md_data_o),
        .md_write_o(c_md_write_o),
        .md_mask_o(c_md_mask_o),
        .md_owner_o(c_md_owner_o),
        .md_burst_o(c_md_burst_o),
        .md_valid_i(DBypass ? 1'b0 : md_valid_i),
        .md_ready_o(c_md_ready_o),
        .md_data_i(md_data_i),
        .md_error_i(md_error_i),
        .md_owner_i(md_owner_i),
        .mem_sync_o(c_mem_sync_o),
        .mem_sync_i(mem_sync_i),
        .d_drain_i(DBypass ? 1'b0 : s_d_drain),
        .c_empty_i(s_sb_empty),.c_addr_i(d_addr_i),.c_write_i(d_write_i),.c_size_i(d_size_i),.c_mask_i(d_mask_i),
        .posted_pending_o(c_posted_pending));
    assign i_ready_o = IBypass ? mi_ready_i : c_i_ready_o;
    assign mi_valid_o = IBypass ? i_valid_i : c_mi_valid_o;
    assign mi_addr_o = IBypass ? i_addr_i : c_mi_addr_o;
    assign mi_id_o = IBypass ? i_id_i : c_mi_id_o;
    assign mi_burst_o = !IBypass && c_mi_burst_o;
    assign i_valid_o = IBypass ? mi_valid_i : c_i_valid_o;
    assign mi_ready_o = IBypass ? i_ready_i : c_mi_ready_o;
    assign i_data_o = IBypass ? mi_data_i : c_i_data_o;
    assign i_error_o = IBypass ? mi_error_i : c_i_error_o;
    assign i_id_o = IBypass ? mi_id_i : c_i_id_o;
    assign s_d_ready_o = DBypass ? md_ready_i : c_d_ready_o;
    assign md_valid_o = DBypass ? s_d_valid_i : c_md_valid_o;
    assign md_addr_o = DBypass ? s_d_addr_i : c_md_addr_o;
    assign md_data_o = DBypass ? s_d_data_i : c_md_data_o;
    assign md_write_o = DBypass ? s_d_write_i : c_md_write_o;
    assign md_mask_o = DBypass ? s_d_mask_i : c_md_mask_o;
    assign md_owner_o = DBypass ? s_d_owner_i : c_md_owner_o;
    assign md_burst_o = !DBypass && c_md_burst_o;
    assign s_d_valid_o = DBypass ? md_valid_i : c_d_valid_o;
    assign md_ready_o = DBypass ? s_d_ready_i : c_md_ready_o;
    assign s_d_data_o = DBypass ? md_data_i : c_d_data_o;
    assign s_d_error_o = DBypass ? md_error_i : c_d_error_o;
    assign s_d_owner_o = DBypass ? md_owner_i : c_d_owner_o;
    assign mem_sync_o = c_mem_sync_o;
    assign sync_o = c_sync_o;
`ifndef SYNTHESIS
    // T081-A2b coverage: CPU requests to the cache-CSR window held while the store buffer still drains.
    longint unsigned a2b_csr_wait = 0, a2b_csr_drain_accept = 0;
    always @(posedge clk_i) if (!rst_i && d_valid_i && d_addr_i[31:6] == (32'h40000100 >> 6) && !s_sb_empty) begin
        a2b_csr_wait++;
        if (s_d_valid_i && s_d_ready_o) a2b_csr_drain_accept++;
    end
    final if (ClassifyBypass && !DBypass) $display("V2_T081A2B_COVERAGE csr_wait_cycles=%0d drains_accepted_while_csr_waits=%0d",a2b_csr_wait,a2b_csr_drain_accept);
`endif
endmodule
