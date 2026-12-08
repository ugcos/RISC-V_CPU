// Native I64/D32 cache boundary. Backing interfaces retain their original IDs.
// Maintenance is blocking and registered; an accepted store is never replayed.
module cache_frontend_native #(
    parameter bit CACHE_ENABLE = 1, IEnable = 1, DEnable = 1,
    parameter integer IBytes = 4096, DBytes = 2048,
    parameter logic [31:0] RamBase = 32'h80000000, RamLimit = 32'h80007fe0,
    parameter logic [31:0] UncachedBase = 0, UncachedLimit = 0,
    // Linux C2 (docs/linux/I_DDR_INTERFACE.md 2.7): second executable window (I fetch accepted, I-cacheable) and
    // second D-cacheable window, both [Base, Limit), 32-byte aligned, Limit = 0 means off (default; then the
    // logic is identical to the RAM-only build). Neither may overlap [RamBase, RamLimit); the Uncached window
    // still carves lines out of either. Writes into a D-cacheable DDR window stay blocking write-through
    // (PostedWriteHit only applies to store-buffer drains, which are RAM-only).
    parameter logic [31:0] IExecBase = 0, IExecLimit = 0,
    parameter logic [31:0] DdrCacheBase = 0, DdrCacheLimit = 0,
    parameter bit PostedWriteHit = 0, // T081-A2, see native_cache
    // T081-A2b ClassifyBypass: FastHit classification and cache-CSR decode use the raw CPU request (c_*) instead
    // of the store-buffer-selected d_*. Equivalent: a drain is always an in-RAM write (never FastHit, never CSR);
    // a pass-through d_* equals c_*; a CPU request outside RAM passes only while the buffer is empty.
    parameter bit ClassifyBypass = 0,
    // BurstRead (docs/linux/BURST_DESIGN.md 2.1; 0 = unchanged): fills of lines in the DDR D-cacheable window
    // (md_burst_o) and in the DDR executable window (mi_burst_o) are one whole-line backend request each.
    // Local RAM lines keep one request per beat.
    parameter bit BurstRead = 0,
    parameter bit IMetaLutRam = 0           // pipelined_icache MetaLutRam; 0 = unchanged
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
    input wire d_drain_i,          // T081-A2: D request is a store-buffer drain
    output wire posted_pending_o,  // T081-A2: a posted write awaits its backend ack
    input wire c_empty_i,          // T081-A2b: store buffer holds no entry (registered)
    input wire [31:0] c_addr_i, input wire c_write_i, input wire [1:0] c_size_i, input wire [3:0] c_mask_i
);
    if (!CACHE_ENABLE) begin : gen_bypass
        assign mi_valid_o = i_valid_i;
        assign i_ready_o = mi_ready_i;
        assign mi_addr_o = i_addr_i;
        assign mi_id_o = i_id_i;
        assign mi_burst_o = 1'b0;
        assign md_burst_o = 1'b0;
        assign i_valid_o = mi_valid_i;
        assign mi_ready_o = i_ready_i;
        assign i_data_o = mi_data_i;
        assign i_error_o = mi_error_i;
        assign i_id_o = mi_id_i;
        assign md_valid_o = d_valid_i;
        assign d_ready_o = md_ready_i;
        assign md_addr_o = d_addr_i;
        assign md_data_o = d_data_i;
        assign md_write_o = d_write_i;
        assign md_mask_o = d_mask_i;
        assign md_owner_o = d_owner_i;
        assign d_valid_o = md_valid_i;
        assign md_ready_o = d_ready_i;
        assign d_data_o = md_data_i;
        assign d_error_o = md_error_i;
        assign d_owner_o = md_owner_i;
        assign mem_sync_o = sync_i;
        assign sync_o = mem_sync_i;
        assign posted_pending_o = 1'b0;
    end else begin : gen_cache
        typedef enum logic [1:0] {Run, Drain, Maintain, Finish} state_t;
        state_t state_q;
        logic from_sync_q, target_i_q, target_d_q, invalidate_i_q, invalidate_d_q, global_q;
        logic [31:0] base_q, end_q;
        logic csr_valid_q, csr_error_q;
        logic [31:0] csr_data_q;
        logic [2:0] csr_owner_q;
        wire [31:0] k_addr = ClassifyBypass ? c_addr_i : d_addr_i;
        wire k_write = ClassifyBypass ? c_write_i : d_write_i;
        wire [1:0] k_size = ClassifyBypass ? c_size_i : d_size_i;
        wire [3:0] k_mask = ClassifyBypass ? c_mask_i : d_mask_i;
        wire csr = (!ClassifyBypass || c_empty_i) && k_addr[31:6] == (32'h40000100 >> 6);
        wire ic_ready, dc_ready, ic_idle, dc_idle, ic_done, dc_done;
        wire dc_valid, dc_error;
        wire [31:0] dc_data;
        wire [2:0] dc_owner;
        wire [31:0] ihits, imisses, dhits, dmisses, ifills, dfills, iactive, dactive;
        wire allow_new = state_q == Run && !sync_i;
        wire csr_ready = allow_new && dc_idle && !csr_valid_q;
        wire csr_accept = d_valid_i && csr && csr_ready;
        wire csr_aligned = k_addr[1:0] == 0 && k_size == 2 &&
            (!k_write || k_mask == 4'hf);
        wire command_ok = d_data_i[31:5] == 0 && d_data_i[1:0] != 0 &&
            (d_data_i[3] || d_data_i[4]) && (d_data_i[2] || end_q >= base_q);
        wire [31:0] iline = {i_addr_i[31:5],5'b0};
        wire [31:0] dline = {d_addr_i[31:5],5'b0};
        localparam bit IExecOn = IExecLimit != 0, DdrCacheOn = DdrCacheLimit != 0;
        wire iexec_line = IExecOn && iline >= IExecBase && ({1'b0,iline}+33'd32) <= {1'b0,IExecLimit};
        wire ddr_dline = DdrCacheOn && dline >= DdrCacheBase && ({1'b0,dline}+33'd32) <= {1'b0,DdrCacheLimit};
        wire icacheable = IEnable && ((iline >= RamBase &&
            ({1'b0,iline}+33'd32) <= {1'b0,RamLimit}) || iexec_line) &&
            !(iline < UncachedLimit && ({1'b0,iline}+33'd32) > {1'b0,UncachedBase});
        wire dcacheable = DEnable && ((dline >= RamBase &&
            ({1'b0,dline}+33'd32) <= {1'b0,RamLimit}) || ddr_dline) &&
            !(dline < UncachedLimit && ({1'b0,dline}+33'd32) > {1'b0,UncachedBase});
        wire ireject = i_addr_i[2:0] != 0 || ((i_addr_i < RamBase ||
            ({1'b0,i_addr_i}+33'd8) > {1'b0,RamLimit}) &&
            !(IExecOn && i_addr_i >= IExecBase && ({1'b0,i_addr_i}+33'd8) <= {1'b0,IExecLimit}));
        wire dreject = d_size_i == 3 || (d_size_i == 2 && d_addr_i[1:0] != 0) ||
            (d_size_i == 1 && d_addr_i[0]);
        wire [31:0] kline = {k_addr[31:5],5'b0};
        wire ddr_kline = DdrCacheOn && kline >= DdrCacheBase && ({1'b0,kline}+33'd32) <= {1'b0,DdrCacheLimit};
        wire kcacheable = DEnable && ((kline >= RamBase &&
            ({1'b0,kline}+33'd32) <= {1'b0,RamLimit}) || ddr_kline) &&
            !(kline < UncachedLimit && ({1'b0,kline}+33'd32) > {1'b0,UncachedBase});
        wire kreject = k_size == 3 || (k_size == 2 && k_addr[1:0] != 0) ||
            (k_size == 1 && k_addr[0]);
`ifndef SYNTHESIS
        // Linux C2 parameter contract (elaboration-time constants, checked once at time 0).
        initial begin
            if (IExecOn && (IExecBase[4:0] != 0 || IExecLimit[4:0] != 0 || IExecBase >= IExecLimit))
                $fatal(1, "C2_IEXEC_RANGE: base/limit must be 32-byte aligned with base < limit");
            if (DdrCacheOn && (DdrCacheBase[4:0] != 0 || DdrCacheLimit[4:0] != 0 || DdrCacheBase >= DdrCacheLimit))
                $fatal(1, "C2_DDRCACHE_RANGE: base/limit must be 32-byte aligned with base < limit");
            if (IExecOn && IExecBase < RamLimit && IExecLimit > RamBase) $fatal(1, "C2_IEXEC_OVERLAPS_RAM");
            if (DdrCacheOn && DdrCacheBase < RamLimit && DdrCacheLimit > RamBase) $fatal(1, "C2_DDRCACHE_OVERLAPS_RAM");
            if (!IExecOn && IExecBase != 0) $fatal(1, "C2_IEXEC_BASE_WITHOUT_LIMIT");
            if (!DdrCacheOn && DdrCacheBase != 0) $fatal(1, "C2_DDRCACHE_BASE_WITHOUT_LIMIT");
        end
        // T081-A2b equivalence: CSR decode from the classification view matches the selected request.
        wire chk_csr = d_addr_i[31:6] == (32'h40000100 >> 6);
        always @(posedge clk_i) if (!rst_i && d_valid_i && (csr !== chk_csr ||
            (chk_csr && (k_addr !== d_addr_i || k_write !== d_write_i || k_size !== d_size_i || k_mask !== d_mask_i))))
            $fatal(1,"A2B_CSR_CLASSIFY_MISMATCH");
`endif
        assign i_ready_o = allow_new && ic_ready;
        assign d_ready_o = csr ? csr_ready : (allow_new && !csr_valid_q && dc_ready);
        assign d_valid_o = csr_valid_q || dc_valid;
        assign d_data_o = csr_valid_q ? csr_data_q : dc_data;
        assign d_error_o = csr_valid_q ? csr_error_q : dc_error;
        assign d_owner_o = csr_valid_q ? csr_owner_q : dc_owner;
        assign mem_sync_o = state_q == Drain;
        assign sync_o = state_q == Finish && from_sync_q && !rst_i;
        pipelined_icache #(.DataWidth(64),.IdWidth(1),.ErrorWidth(2),.Capacity(IBytes),.ReadOnly(1),.BurstRead(BurstRead),.MetaLutRam(IMetaLutRam)) u_icache (
            .clk_i(clk_i),.rst_i(rst_i),.req_valid_i(i_valid_i && allow_new),.req_ready_o(ic_ready),
            .req_addr_i(i_addr_i),.req_data_i(64'b0),.req_write_i(1'b0),.req_cached_i(icacheable),.req_burst_i(iexec_line),
            .req_error_i(ireject),.req_mask_i(8'hff),.req_id_i(i_id_i),
            .rsp_valid_o(i_valid_o),.rsp_ready_i(i_ready_i),.rsp_data_o(i_data_o),.rsp_error_o(i_error_o),.rsp_id_o(i_id_o),
            .mem_valid_o(mi_valid_o),.mem_ready_i(mi_ready_i),.mem_addr_o(mi_addr_o),.mem_data_o(),
            .mem_write_o(),.mem_burst_o(mi_burst_o),.mem_mask_o(),.mem_id_o(mi_id_o),
            .mem_valid_i(mi_valid_i),.mem_ready_o(mi_ready_o),.mem_data_i(mi_data_i),.mem_error_i(mi_error_i),.mem_id_i(mi_id_i),
            .maint_i(state_q == Maintain && target_i_q),.maint_invalidate_i(invalidate_i_q),.maint_global_i(global_q),
            .maint_base_i(base_q),.maint_end_i(end_q),.maint_done_o(ic_done),.idle_o(ic_idle),
            .hits_o(ihits),.misses_o(imisses),.refill_beats_o(ifills),.active_cycles_o(iactive));
        native_cache #(.Capacity(DBytes),.PostedWriteHit(PostedWriteHit),.BurstRead(BurstRead)) u_dcache (
            .clk_i(clk_i),.rst_i(rst_i),.req_valid_i(d_valid_i && !csr && allow_new && !csr_valid_q),.req_ready_o(dc_ready),
            .req_addr_i(d_addr_i),.req_data_i(d_data_i),.req_write_i(d_write_i),.req_cached_i(dcacheable),.req_burst_i(ddr_dline),.req_posted_ok_i(d_drain_i),
            .cls_valid_i(!ClassifyBypass || !d_drain_i),.cls_addr_i(k_addr),.cls_write_i(k_write),.cls_cached_i(kcacheable),.cls_error_i(kreject),
            .req_error_i(dreject),.req_mask_i(d_mask_i),.req_id_i(d_owner_i),
            .rsp_valid_o(dc_valid),.rsp_ready_i(d_ready_i && !csr_valid_q),.rsp_data_o(dc_data),.rsp_error_o(dc_error),.rsp_id_o(dc_owner),
            .mem_valid_o(md_valid_o),.mem_ready_i(md_ready_i),.mem_addr_o(md_addr_o),.mem_data_o(md_data_o),
            .mem_write_o(md_write_o),.mem_burst_o(md_burst_o),.mem_mask_o(md_mask_o),.mem_id_o(md_owner_o),
            .mem_valid_i(md_valid_i),.mem_ready_o(md_ready_o),.mem_data_i(md_data_i),.mem_error_i(md_error_i),.mem_id_i(md_owner_i),
            .maint_i(state_q == Maintain && target_d_q),.maint_invalidate_i(invalidate_d_q),.maint_global_i(global_q),
            .maint_base_i(base_q),.maint_end_i(end_q),.maint_done_o(dc_done),.idle_o(dc_idle),.posted_pending_o(posted_pending_o),
            .hits_o(dhits),.misses_o(dmisses),.refill_beats_o(dfills),.active_cycles_o(dactive));
        always_ff @(posedge clk_i) begin
            if (rst_i) begin
                state_q <= Run;
                from_sync_q <= 0;
                target_i_q <= 0;
                target_d_q <= 0;
                invalidate_i_q <= 0;
                invalidate_d_q <= 0;
                global_q <= 0;
                base_q <= 0;
                end_q <= 0;
                csr_valid_q <= 0;
                csr_data_q <= 0;
                csr_error_q <= 0;
                csr_owner_q <= 0;
            end else begin
                if (csr_valid_q && d_ready_i) csr_valid_q <= 0;
                case (state_q)
                    Run: begin
                        if (sync_i) begin
                            from_sync_q <= 1;
                            target_i_q <= 1;
                            target_d_q <= 1;
                            invalidate_i_q <= 1;
                            invalidate_d_q <= 0;
                            global_q <= 1;
                            state_q <= Drain;
                        end else if (csr_accept) begin
                            csr_owner_q <= d_owner_i;
                            csr_valid_q <= 1;
                            csr_data_q <= 0;
                            csr_error_q <= !csr_aligned;
                            if (csr_aligned) begin
                                if (k_write) case (k_addr[5:0])
                                    6'h04: base_q <= d_data_i;
                                    6'h08: end_q <= d_data_i;
                                    6'h00: begin
                                        if (!command_ok) csr_error_q <= 1;
                                        else begin
                                            csr_valid_q <= 0;
                                            from_sync_q <= 0;
                                            target_i_q <= d_data_i[3];
                                            target_d_q <= d_data_i[4];
                                            invalidate_i_q <= d_data_i[0];
                                            invalidate_d_q <= d_data_i[0];
                                            global_q <= d_data_i[2];
                                            state_q <= Drain;
                                        end
                                    end
                                    default: csr_error_q <= 1;
                                endcase
                                else case (k_addr[5:0])
                                    6'h00: csr_data_q <= 0;
                                    6'h04: csr_data_q <= base_q;
                                    6'h08: csr_data_q <= end_q;
                                    6'h10: csr_data_q <= ihits;
                                    6'h14: csr_data_q <= imisses;
                                    6'h18: csr_data_q <= dhits;
                                    6'h1c: csr_data_q <= dmisses;
                                    6'h20: csr_data_q <= ifills;
                                    6'h24: csr_data_q <= dfills;
                                    6'h28: csr_data_q <= iactive;
                                    6'h2c: csr_data_q <= dactive;
                                    default: csr_error_q <= 1;
                                endcase
                            end
                        end
                    end
                    Drain: if (ic_idle && dc_idle && mem_sync_i) state_q <= Maintain;
                    Maintain: if ((!target_i_q || ic_done) && (!target_d_q || dc_done)) begin
                        state_q <= Finish;
                        if (!from_sync_q) csr_valid_q <= 1;
                    end
                    Finish: begin
                        if ((from_sync_q && !sync_i) || (!from_sync_q && csr_valid_q && d_ready_i)) state_q <= Run;
                    end
                    default: state_q <= Run;
                endcase
            end
        end
    end
endmodule
