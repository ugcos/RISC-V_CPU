// T078 DCache RAM-mapping fix (board failure 2026-10-22): data arrays must map to DRM with their own
// variant: tag AND data arrays forced to distributed RAM (no merged x72 bwe DRM at all). Behaviour unchanged.
// Single outstanding native cache. Request identity lives until response consume.
// T076 FastHit candidate: a cached load hit classified at accept answers in Lookup.
// Data RAM has synchronous reads and no reset; valid bits gate all reuse.
module native_cache #(
    parameter integer DataWidth = 32, IdWidth = 3, ErrorWidth = 1,
    parameter integer Capacity = 2048, LineBytes = 32,
    parameter bit ReadOnly = 0,
    // BurstRead (docs/linux/BURST_DESIGN.md 2.2; 0 = unchanged): a fill of a request accepted with req_burst_i asks
    // the backend once (mem_burst_o, beat 0 = line base) and then takes all beats in FillWait without re-requesting.
    parameter bit BurstRead = 0,
    // T081-A2 PostedWriteHit: a cached write hit tagged req_posted_ok_i (store-buffer drain) updates the data array
    // when the backend accepts the write and answers at once. One backend ack may stay pending; it blocks every
    // later backend request and idle_o. 0 keeps the original blocking write-through bit for bit.
    parameter bit PostedWriteHit = 0
) (
    input wire clk_i, rst_i,
    input wire req_valid_i, output wire req_ready_o,
    input wire [31:0] req_addr_i,
    input wire [DataWidth-1:0] req_data_i,
    input wire req_write_i, req_cached_i, req_error_i, req_posted_ok_i, req_burst_i,
    // T081-A2b: FastHit classification view of the request. Must equal req_* whenever cls_valid_i is set and the
    // request is accepted; cls_valid_i=0 only for requests that never classify as fast (store-buffer drains).
    input wire cls_valid_i, input wire [31:0] cls_addr_i, input wire cls_write_i, cls_cached_i, cls_error_i,
    input wire [DataWidth/8-1:0] req_mask_i,
    input wire [IdWidth-1:0] req_id_i,
    output wire rsp_valid_o, input wire rsp_ready_i,
    output wire [DataWidth-1:0] rsp_data_o,
    output wire [ErrorWidth-1:0] rsp_error_o,
    output wire [IdWidth-1:0] rsp_id_o,
    output wire mem_valid_o, input wire mem_ready_i,
    output wire [31:0] mem_addr_o,
    output wire [DataWidth-1:0] mem_data_o,
    output wire mem_write_o, mem_burst_o,
    output wire [DataWidth/8-1:0] mem_mask_o,
    output wire [IdWidth-1:0] mem_id_o,
    input wire mem_valid_i, output wire mem_ready_o,
    input wire [DataWidth-1:0] mem_data_i,
    input wire [ErrorWidth-1:0] mem_error_i,
    input wire [IdWidth-1:0] mem_id_i,
    input wire maint_i, maint_invalidate_i, maint_global_i,
    input wire [31:0] maint_base_i, maint_end_i,
    output wire maint_done_o, idle_o,
    output wire [31:0] hits_o, misses_o, refill_beats_o, active_cycles_o,
    output wire posted_pending_o
);
    localparam integer BeatBytes = DataWidth/8;
    localparam integer ByteBits = $clog2(BeatBytes);
    localparam integer LineBits = $clog2(LineBytes);
    localparam integer Sets = Capacity/(2*LineBytes);
    localparam integer SetBits = $clog2(Sets);
    localparam integer TagBits = 32-LineBits-SetBits;
    localparam integer BeatBits = LineBits-ByteBits;
    localparam integer Beats = LineBytes/BeatBytes;
    localparam integer Rows = Capacity/(2*BeatBytes);
    localparam integer RowBits = $clog2(Rows);
    typedef enum logic [3:0] {Idle, Lookup, Send, Wait, FillSend, FillWait,
        Response, Scan, MaintDone} state_t;
    state_t state_q;
    logic [31:0] addr_q;
    logic [DataWidth-1:0] write_data_q, result_q;
    logic [BeatBytes-1:0] mask_q;
    logic [IdWidth-1:0] id_q;
    logic write_q, cached_q, reject_q, way_q, hit_q, fill_error_q, burst_q;
    logic fast_q, fast_way_q;
    logic posted_ok_q, ack_pending_q;
    logic [IdWidth-1:0] ack_id_q;
    logic [ErrorWidth-1:0] error_q;
    logic [BeatBits-1:0] beat_q;
    logic [SetBits-1:0] scan_q;
    logic [Sets-1:0] valid0_q, valid1_q, lru_q;
    logic [TagBits-1:0] tags0 [0:Sets-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [TagBits-1:0] tags1 [0:Sets-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [DataWidth-1:0] data0 [0:Rows-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [DataWidth-1:0] data1 [0:Rows-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [DataWidth-1:0] read0_q, read1_q;
    logic [DataWidth-1:0] merged_store;
    logic [31:0] hits_q, misses_q, fills_q, active_q;
    wire [SetBits-1:0] set_index = addr_q[LineBits+SetBits-1:LineBits];
    wire [TagBits-1:0] tag = addr_q[31:LineBits+SetBits];
    wire [BeatBits-1:0] requested_beat = addr_q[LineBits-1:ByteBits];
    wire hit0 = valid0_q[set_index] && tags0[set_index] == tag;
    wire hit1 = valid1_q[set_index] && tags1[set_index] == tag;
    wire victim = !valid0_q[set_index] ? 1'b0 :
        (!valid1_q[set_index] ? 1'b1 : lru_q[set_index]);
    // T076 FastHit: classify the incoming request against tag/valid state before
    // the accept edge. No accepting state can change tags or valid bits on that edge.
    wire [SetBits-1:0] req_set = cls_addr_i[LineBits+SetBits-1:LineBits];
    wire [TagBits-1:0] req_tag = cls_addr_i[31:LineBits+SetBits];
    wire req_hit0 = valid0_q[req_set] && tags0[req_set] == req_tag;
    wire req_hit1 = valid1_q[req_set] && tags1[req_set] == req_tag;
    wire req_fast = cls_valid_i && cls_cached_i && !cls_error_i && !(cls_write_i && !ReadOnly) && (req_hit0 || req_hit1);
    wire fast_rsp = state_q == Lookup && fast_q;
    wire fill_return = state_q == FillWait && mem_valid_i;
    wire store_return = state_q == Wait && mem_valid_i && write_q && cached_q && hit_q;
    wire posted = PostedWriteHit && state_q == Send && write_q && cached_q && hit_q && !reject_q && posted_ok_q;
    wire posted_accept = posted && mem_valid_o && mem_ready_i;
    wire ack_return = ack_pending_q && mem_valid_i;
    wire ram_write = !rst_i && ((!(|mem_error_i) && (fill_return || store_return)) || posted_accept);
    wire [RowBits-1:0] write_row = fill_return ? {set_index,beat_q} :
        addr_q[LineBits+SetBits-1:ByteBits];
    wire [31:0] scan_line0 = {tags0[scan_q],scan_q,{LineBits{1'b0}}};
    wire [31:0] scan_line1 = {tags1[scan_q],scan_q,{LineBits{1'b0}}};
    wire overlap0 = maint_end_i > maint_base_i && {1'b0,scan_line0} < {1'b0,maint_end_i} &&
        ({1'b0,scan_line0}+33'(LineBytes)) > {1'b0,maint_base_i};
    wire overlap1 = maint_end_i > maint_base_i && {1'b0,scan_line1} < {1'b0,maint_end_i} &&
        ({1'b0,scan_line1}+33'(LineBytes)) > {1'b0,maint_base_i};

    // T072 scheme A: retire the old response and accept the next serialized
    // request on one edge. The old response remains driven from result_q/id_q
    // until that edge; the new request starts Lookup after the edge.
    assign req_ready_o = !rst_i && !maint_i &&
        (state_q == Idle || ((state_q == Response || fast_rsp) && rsp_ready_i));
    assign rsp_valid_o = !rst_i && (state_q == Response || fast_rsp);
    assign rsp_data_o = fast_rsp ? (fast_way_q ? read1_q : read0_q) : result_q;
    assign rsp_error_o = error_q;
    assign rsp_id_o = id_q;
    assign mem_valid_o = !rst_i && (state_q == Send || state_q == FillSend) && !ack_pending_q;
    assign mem_addr_o = state_q == FillSend ?
        {addr_q[31:LineBits],beat_q,{ByteBits{1'b0}}} : addr_q;
    assign mem_data_o = write_data_q;
    assign mem_write_o = !ReadOnly && state_q == Send && write_q;
    assign mem_burst_o = BurstRead && state_q == FillSend && burst_q;
    assign mem_mask_o = mask_q;
    assign mem_id_o = id_q;
    assign mem_ready_o = !rst_i && (state_q == Wait || state_q == FillWait || ack_pending_q);
    assign maint_done_o = !rst_i && state_q == MaintDone;
    assign idle_o = state_q == Idle && !ack_pending_q;
    assign posted_pending_o = ack_pending_q;
    assign hits_o = hits_q;
    assign misses_o = misses_q;
    assign refill_beats_o = fills_q;
    assign active_cycles_o = active_q;

    // The blocking store retains the accepted lookup word until backing ack.
    // Merge it outside RAM so ADS sees exactly one whole-word write per way.
    always_comb begin
        merged_store = way_q ? read1_q : read0_q;
        for (integer b = 0; b < BeatBytes; b = b + 1)
            if (mask_q[b]) merged_store[b*8 +: 8] = write_data_q[b*8 +: 8];
    end
    // One synchronous read and one whole-word write port per way. No reset
    // or asynchronous data selection is placed on the RAM inference template.
    always_ff @(posedge clk_i) begin
        if (req_valid_i && req_ready_o) begin
            read0_q <= data0[req_addr_i[LineBits+SetBits-1:ByteBits]];
            read1_q <= data1[req_addr_i[LineBits+SetBits-1:ByteBits]];
        end
        if (ram_write && !way_q) data0[write_row] <= fill_return ? mem_data_i : merged_store;
        if (ram_write && way_q) data1[write_row] <= fill_return ? mem_data_i : merged_store;
    end
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state_q <= Idle;
            valid0_q <= '0;
            valid1_q <= '0;
            lru_q <= '0;
            addr_q <= 0;
            write_data_q <= 0;
            mask_q <= 0;
            id_q <= 0;
            write_q <= 0;
            cached_q <= 0;
            burst_q <= 0;
            reject_q <= 0;
            way_q <= 0;
            hit_q <= 0;
            fast_q <= 0;
            fast_way_q <= 0;
            fill_error_q <= 0;
            beat_q <= 0;
            scan_q <= 0;
            error_q <= 0;
            result_q <= 0;
            hits_q <= 0;
            misses_q <= 0;
            fills_q <= 0;
            active_q <= 0;
            posted_ok_q <= 0;
            ack_pending_q <= 0;
            ack_id_q <= 0;
        end else begin
            if (ack_return) ack_pending_q <= 0;
            if (posted_accept) begin
                ack_pending_q <= 1;
                ack_id_q <= id_q;
            end
            if (state_q != Idle) active_q <= active_q + 1'b1;
            case (state_q)
                Idle: begin
                    if (maint_i) begin
                        scan_q <= 0;
                        state_q <= maint_invalidate_i ? Scan : MaintDone;
                    end else if (req_valid_i) begin
                        addr_q <= req_addr_i;
                        write_data_q <= req_data_i;
                        mask_q <= req_mask_i;
                        id_q <= req_id_i;
                        write_q <= req_write_i && !ReadOnly; posted_ok_q <= req_posted_ok_i;
                        cached_q <= req_cached_i; burst_q <= BurstRead && req_burst_i;
                        reject_q <= req_error_i;
                        error_q <= 0;
                        hit_q <= 0;
                        fast_q <= req_fast;
                        fast_way_q <= !req_hit0;
                        state_q <= Lookup;
                    end
                end
                Lookup: begin
                    if (fast_q) begin
                        hit_q <= 1;
                        hits_q <= hits_q + 1'b1;
                        way_q <= fast_way_q;
                        lru_q[set_index] <= !fast_way_q;
                        if (rsp_ready_i) begin
                            if (req_valid_i && req_ready_o) begin
                                addr_q <= req_addr_i;
                                write_data_q <= req_data_i;
                                mask_q <= req_mask_i;
                                id_q <= req_id_i;
                                write_q <= req_write_i && !ReadOnly; posted_ok_q <= req_posted_ok_i;
                                cached_q <= req_cached_i; burst_q <= BurstRead && req_burst_i;
                                reject_q <= req_error_i;
                                error_q <= 0;
                                hit_q <= 0;
                                fast_q <= req_fast;
                                fast_way_q <= !req_hit0;
                            end else begin
                                fast_q <= 0;
                                state_q <= Idle;
                            end
                        end else begin
                            result_q <= fast_way_q ? read1_q : read0_q;
                            fast_q <= 0;
                            state_q <= Response;
                        end
                    end else if (reject_q) begin
                        error_q <= '1;
                        result_q <= 0;
                        state_q <= Response;
                    end else if (!cached_q) state_q <= Send;
                    else begin
                        hit_q <= hit0 || hit1;
                        if (hit0 || hit1) begin
                            hits_q <= hits_q + 1'b1;
                            way_q <= !hit0;
                            lru_q[set_index] <= hit0;
                            if (write_q) state_q <= Send;
                            else begin
                                result_q <= hit0 ? read0_q : read1_q;
                                state_q <= Response;
                            end
                        end else begin
                            misses_q <= misses_q + 1'b1;
                            if (write_q) state_q <= Send;
                            else begin
                                way_q <= victim;
                                if (!victim) valid0_q[set_index] <= 0;
                                else valid1_q[set_index] <= 0;
                                beat_q <= 0;
                                fill_error_q <= 0;
                                state_q <= FillSend;
                            end
                        end
                    end
                end
                Send: if (mem_valid_o && mem_ready_i) begin
                    if (posted) begin
                        result_q <= 0;
                        error_q <= 0;
                        state_q <= Response;
                    end else state_q <= Wait;
                end
                Wait: if (mem_valid_i) begin
                    result_q <= mem_data_i;
                    error_q <= mem_error_i;
                    state_q <= Response;
                end
                FillSend: if (mem_valid_o && mem_ready_i) state_q <= FillWait;
                FillWait: if (mem_valid_i) begin
                    fills_q <= fills_q + 1'b1;
                    if (beat_q == requested_beat) begin
                        result_q <= mem_data_i;
                        error_q <= mem_error_i;
                    end
                    if (|mem_error_i) fill_error_q <= 1;
                    if (beat_q == BeatBits'(Beats-1)) begin
                        // A speculative neighboring beat may fail without
                        // faulting a successful demanded word. Never publish
                        // that line; preserve exact requested error bits/ID.
                        if (!fill_error_q && !(|mem_error_i)) begin
                            if (!way_q) begin
                                valid0_q[set_index] <= 1;
                                tags0[set_index] <= tag;
                            end else begin
                                valid1_q[set_index] <= 1;
                                tags1[set_index] <= tag;
                            end
                        end
                        lru_q[set_index] <= !way_q;
                        state_q <= Response;
                    end else begin
                        beat_q <= beat_q + 1'b1;
                        state_q <= BurstRead && burst_q ? FillWait : FillSend;
                    end
                end
                Response: if (rsp_ready_i) begin
                    if (req_valid_i && req_ready_o) begin
                        addr_q <= req_addr_i;
                        write_data_q <= req_data_i;
                        mask_q <= req_mask_i;
                        id_q <= req_id_i;
                        write_q <= req_write_i && !ReadOnly; posted_ok_q <= req_posted_ok_i;
                        cached_q <= req_cached_i; burst_q <= BurstRead && req_burst_i;
                        reject_q <= req_error_i;
                        error_q <= 0;
                        hit_q <= 0;
                        fast_q <= req_fast;
                        fast_way_q <= !req_hit0;
                        state_q <= Lookup;
                    end else state_q <= Idle;
                end
                Scan: begin
                    if (maint_global_i || overlap0) valid0_q[scan_q] <= 0;
                    if (maint_global_i || overlap1) valid1_q[scan_q] <= 0;
                    if (scan_q == SetBits'(Sets-1)) state_q <= MaintDone;
                    else scan_q <= scan_q + 1'b1;
                end
                MaintDone: if (!maint_i) state_q <= Idle;
                default: state_q <= Idle;
            endcase
        end
    end
    initial begin
        if ((DataWidth != 32 && DataWidth != 64) || LineBytes < BeatBytes*2 ||
            (LineBytes & (LineBytes-1)) != 0 || Sets < 2 || (Sets & (Sets-1)) != 0)
            $fatal(1,"Unsupported cache geometry");
    end
`ifndef SYNTHESIS
    always @(posedge clk_i) if (!rst_i && mem_valid_i && mem_ready_o && mem_id_i !== (ack_pending_q ? ack_id_q : id_q))
        $fatal(1,"CACHE_BACKEND_ID_MISMATCH");
    always @(posedge clk_i) if (!rst_i && mem_burst_o && (beat_q != 0 || write_q)) $fatal(1,"CACHE_BURST_NOT_LINE_START");
    // T081-A2 invariants I1-I7 (docs/t081/A2_DESIGN.md, A2_PRECHECK.md).
    always @(posedge clk_i) if (!rst_i) begin
        if (ack_pending_q && mem_valid_o) $fatal(1,"A2_I1_SECOND_BACKEND_REQUEST");
        if (ack_pending_q && (state_q == Wait || state_q == FillWait)) $fatal(1,"A2_ACK_OVERLAP");
        if (ack_return && (|mem_error_i)) $fatal(1,"A2_POSTED_WRITE_ERROR");
        if (posted_accept && ack_pending_q) $fatal(1,"A2_I2_PENDING_OVERWRITE");
        if (posted_accept && req_valid_i && req_ready_o) $fatal(1,"A2_I7_SAME_EDGE_ARRAY_READ");
        if (!PostedWriteHit && (ack_pending_q || posted)) $fatal(1,"A2_DISABLED_PATH_ACTIVE");
    end
    // T081-A2b equivalence: the classification view must reproduce the FastHit decision of the accepted request.
    wire [SetBits-1:0] chk_set = req_addr_i[LineBits+SetBits-1:LineBits];
    wire chk_hit0 = valid0_q[chk_set] && tags0[chk_set] == req_addr_i[31:LineBits+SetBits];
    wire chk_hit1 = valid1_q[chk_set] && tags1[chk_set] == req_addr_i[31:LineBits+SetBits];
    wire chk_fast = req_cached_i && !req_error_i && !(req_write_i && !ReadOnly) && (chk_hit0 || chk_hit1);
    always @(posedge clk_i) if (!rst_i && req_valid_i && req_ready_o && (req_fast !== chk_fast || (chk_fast && req_hit0 !== chk_hit0)))
        $fatal(1,"A2B_CLASSIFY_MISMATCH");
    longint unsigned a2_posted = 0, a2_pending_cycles = 0, a2_hits_while_pending = 0, a2_blocked_backend = 0, a2_untagged_write_hits = 0;
    always @(posedge clk_i) if (!rst_i) begin
        if (posted_accept) a2_posted++;
        if (ack_pending_q) a2_pending_cycles++;
        if (ack_pending_q && state_q == Lookup && !write_q && cached_q && !reject_q && (hit0 || hit1)) a2_hits_while_pending++;
        if (ack_pending_q && (state_q == Send || state_q == FillSend)) a2_blocked_backend++;
        if (state_q == Send && write_q && cached_q && hit_q && !posted_ok_q) a2_untagged_write_hits++;
    end
    final if (PostedWriteHit) $display("V2_T081A2_COVERAGE posted=%0d pending_cycles=%0d hits_while_pending=%0d blocked_backend=%0d untagged_write_hits=%0d",
        a2_posted, a2_pending_cycles, a2_hits_while_pending, a2_blocked_backend, a2_untagged_write_hits);
    // FastHit equivalence: the accept-edge classification equals the Lookup classification.
    always @(posedge clk_i) if (!rst_i && state_q == Lookup &&
        fast_q !== (cached_q && !reject_q && !write_q && (hit0 || hit1) && (fast_way_q == !hit0 || !fast_q)))
        $fatal(1,"CACHE_FASTHIT_CLASSIFICATION_MISMATCH");
`endif
endmodule
