// Isolated I-only hit pipeline; one lookup/miss and four reserved response slots.
// T078 candidate (FastHit=1): a cached hit found in Lookup is answered in that same cycle when
// the response queue is empty; otherwise, or when not consumed, it is queued exactly as before.
// Data RAM has synchronous reads and no reset; valid bits gate all reuse.
module pipelined_icache #(
    parameter integer DataWidth = 32, IdWidth = 3, ErrorWidth = 1,
    parameter integer Capacity = 2048, LineBytes = 32,
    parameter bit ReadOnly = 0,
    parameter bit FastHit = 1,
    // BurstRead (docs/linux/BURST_DESIGN.md 2.2; 0 = unchanged): a fill of a request accepted with req_burst_i asks
    // the backend once (mem_burst_o, beat 0 = line base) and then takes all beats in FillWait without re-requesting.
    parameter bit BurstRead = 0,
    // MetaLutRam (docs/soc/pnr_optimization_report.md, round 2; 0 = unchanged): valid/LRU bits are LUT-RAM
    // (one write address per cycle: scan_q in Scan or the reset scan, set_index otherwise) instead of 3*Sets
    // flip-flops. They are cleared by a Sets-cycle scan after reset; during it the cache accepts nothing.
    parameter bit MetaLutRam = 0
) (
    input wire clk_i, rst_i,
    input wire req_valid_i, output wire req_ready_o,
    input wire [31:0] req_addr_i,
    input wire [DataWidth-1:0] req_data_i,
    input wire req_write_i, req_cached_i, req_error_i, req_burst_i,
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
    output wire [31:0] hits_o, misses_o, refill_beats_o, active_cycles_o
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
    // Credit covers queued responses plus the single lookup or blocking miss.
    // Request-ready depends on registered credit, never downstream-ready.
    logic [2:0] used_q, response_count_q;
    logic [1:0] head_q, tail_q;
    logic [DataWidth-1:0] response_data [0:3];
    logic [ErrorWidth-1:0] response_error [0:3];
    logic [IdWidth-1:0] response_id [0:3];
    logic push;
    logic [DataWidth-1:0] push_data;
    logic [ErrorWidth-1:0] push_error;
    wire accept = req_valid_i && req_ready_o;
    wire consume = rsp_valid_o && rsp_ready_i;
    logic [31:0] addr_q;
    logic [DataWidth-1:0] write_data_q, result_q;
    logic [BeatBytes-1:0] mask_q;
    logic [IdWidth-1:0] id_q;
    logic write_q, cached_q, reject_q, way_q, hit_q, fill_error_q, burst_q;
    logic [ErrorWidth-1:0] error_q;
    logic [BeatBits-1:0] beat_q;
    logic [SetBits-1:0] scan_q;
    logic valid0_q [0:Sets-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic valid1_q [0:Sets-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic lru_q [0:Sets-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic init_q;                       // MetaLutRam: reset scan running
    wire init_busy = MetaLutRam && init_q;
    logic [TagBits-1:0] tags0 [0:Sets-1], tags1 [0:Sets-1];
    logic [DataWidth-1:0] data0 [0:Rows-1], data1 [0:Rows-1];
    logic [DataWidth-1:0] read0_q, read1_q;
    logic [DataWidth-1:0] merged_store;
    logic [31:0] hits_q, misses_q, fills_q, active_q;
    wire [SetBits-1:0] set_index = addr_q[LineBits+SetBits-1:LineBits];
    wire [TagBits-1:0] tag = addr_q[31:LineBits+SetBits];
    wire [BeatBits-1:0] requested_beat = addr_q[LineBits-1:ByteBits];
    // the only write address of valid0_q/valid1_q/lru_q in a cycle (identical to the per-state indices)
    wire [SetBits-1:0] meta_wa = (init_busy || state_q == Scan) ? scan_q : set_index;
    wire hit0 = valid0_q[set_index] && tags0[set_index] == tag;
    wire hit1 = valid1_q[set_index] && tags1[set_index] == tag;
    wire victim = !valid0_q[set_index] ? 1'b0 :
        (!valid1_q[set_index] ? 1'b1 : lru_q[set_index]);
    wire fill_return = state_q == FillWait && mem_valid_i;
    wire store_return = state_q == Wait && mem_valid_i && write_q && cached_q && hit_q;
    wire ram_write = !rst_i && !(|mem_error_i) && (fill_return || store_return);
    wire [RowBits-1:0] write_row = fill_return ? {set_index,beat_q} :
        addr_q[LineBits+SetBits-1:ByteBits];
    wire [31:0] scan_line0 = {tags0[scan_q],scan_q,{LineBits{1'b0}}};
    wire [31:0] scan_line1 = {tags1[scan_q],scan_q,{LineBits{1'b0}}};
    wire overlap0 = maint_end_i > maint_base_i && {1'b0,scan_line0} < {1'b0,maint_end_i} &&
        ({1'b0,scan_line0}+33'(LineBytes)) > {1'b0,maint_base_i};
    wire overlap1 = maint_end_i > maint_base_i && {1'b0,scan_line1} < {1'b0,maint_end_i} &&
        ({1'b0,scan_line1}+33'(LineBytes)) > {1'b0,maint_base_i};

    wire lookup_finishes = state_q == Lookup &&
        (reject_q || (cached_q && (hit0 || hit1)));
    assign req_ready_o = !rst_i && !maint_i && !init_busy && used_q < 4 &&
        (state_q == Idle || lookup_finishes);
    // FastHit bypass: queue empty and this Lookup hits. Credit was reserved at accept.
    wire fast_hit = FastHit && state_q == Lookup && !reject_q && cached_q && (hit0 || hit1);
    wire queue_empty = response_count_q == 0;
    wire bypass = fast_hit && queue_empty;
    assign rsp_valid_o = !rst_i && (!queue_empty || bypass);
    assign rsp_data_o = queue_empty ? (hit0 ? read0_q : read1_q) : response_data[head_q];
    assign rsp_error_o = queue_empty ? '0 : response_error[head_q];
    assign rsp_id_o = queue_empty ? id_q : response_id[head_q];
    wire consume_queue = consume && !queue_empty;
    wire enqueue = push && !(bypass && rsp_ready_i);
    assign mem_valid_o = !rst_i && (state_q == Send || state_q == FillSend);
    assign mem_addr_o = state_q == FillSend ?
        {addr_q[31:LineBits],beat_q,{ByteBits{1'b0}}} : addr_q;
    assign mem_data_o = write_data_q;
    assign mem_write_o = !ReadOnly && state_q == Send && write_q;
    assign mem_burst_o = BurstRead && state_q == FillSend && burst_q;
    assign mem_mask_o = mask_q;
    assign mem_id_o = id_q;
    assign mem_ready_o = !rst_i && (state_q == Wait || state_q == FillWait);
    assign maint_done_o = !rst_i && state_q == MaintDone;
    assign idle_o = state_q == Idle && used_q == 0 && !init_busy;
    assign hits_o = hits_q;
    assign misses_o = misses_q;
    assign refill_beats_o = fills_q;
    assign active_cycles_o = active_q;

    // A produced response is always covered by previously reserved credit.
    // Hit data and metadata are from the same accepted synchronous read.
    always_comb begin
        push = 0;
        push_data = result_q;
        push_error = error_q;
        if (state_q == Lookup && reject_q) begin
            push = 1;
            push_data = 0;
            push_error = '1;
        end else if (state_q == Lookup && cached_q && (hit0 || hit1)) begin
            push = 1;
            push_data = hit0 ? read0_q : read1_q;
            push_error = 0;
        end else if (state_q == Wait && mem_valid_i) begin
            push = 1;
            push_data = mem_data_i;
            push_error = mem_error_i;
        end else if (fill_return && beat_q == BeatBits'(Beats-1)) begin
            push = 1;
            push_data = beat_q == requested_beat ? mem_data_i : result_q;
            push_error = beat_q == requested_beat ? mem_error_i : error_q;
        end
    end
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            used_q <= 0;
            response_count_q <= 0;
            head_q <= 0;
            tail_q <= 0;
        end else begin
            case ({accept,consume})
                2'b10: used_q <= used_q + 1'b1;
                2'b01: used_q <= used_q - 1'b1;
                default: ;
            endcase
            case ({enqueue,consume_queue})
                2'b10: response_count_q <= response_count_q + 1'b1;
                2'b01: response_count_q <= response_count_q - 1'b1;
                default: ;
            endcase
            if (enqueue) begin
                response_data[tail_q] <= push_data;
                response_error[tail_q] <= push_error;
                response_id[tail_q] <= id_q;
                tail_q <= tail_q + 1'b1;
            end
            if (consume_queue) head_q <= head_q + 1'b1;
        end
    end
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
            if (!MetaLutRam) begin
                valid0_q <= '{default:0};
                valid1_q <= '{default:0};
                lru_q <= '{default:0};
            end
            init_q <= MetaLutRam;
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
            fill_error_q <= 0;
            beat_q <= 0;
            scan_q <= 0;
            error_q <= 0;
            result_q <= 0;
            hits_q <= 0;
            misses_q <= 0;
            fills_q <= 0;
            active_q <= 0;
        end else if (init_busy) begin
            valid0_q[meta_wa] <= 0;
            valid1_q[meta_wa] <= 0;
            lru_q[meta_wa] <= 0;
            if (scan_q == SetBits'(Sets-1)) begin init_q <= 0; scan_q <= 0; end
            else scan_q <= scan_q + 1'b1;
        end else begin
            if (state_q != Idle) active_q <= active_q + 1'b1;
            case (state_q)
                Idle: begin
                    if (maint_i && used_q == 0) begin
                        scan_q <= 0;
                        state_q <= maint_invalidate_i ? Scan : MaintDone;
                    end
                end
                Lookup: begin
                    if (reject_q) begin
                        error_q <= '1;
                        result_q <= 0;
                        state_q <= Idle;
                    end else if (!cached_q) state_q <= Send;
                    else begin
                        hit_q <= hit0 || hit1;
                        if (hit0 || hit1) begin
                            hits_q <= hits_q + 1'b1;
                            way_q <= !hit0;
                            lru_q[meta_wa] <= hit0;
                            if (write_q) state_q <= Send;
                            else begin
                                result_q <= hit0 ? read0_q : read1_q;
                                state_q <= Idle;
                            end
                        end else begin
                            misses_q <= misses_q + 1'b1;
                            if (write_q) state_q <= Send;
                            else begin
                                way_q <= victim;
                                if (!victim) valid0_q[meta_wa] <= 0;
                                else valid1_q[meta_wa] <= 0;
                                beat_q <= 0;
                                fill_error_q <= 0;
                                state_q <= FillSend;
                            end
                        end
                    end
                end
                Send: if (mem_ready_i) state_q <= Wait;
                Wait: if (mem_valid_i) begin
                    result_q <= mem_data_i;
                    error_q <= mem_error_i;
                    state_q <= Idle;
                end
                FillSend: if (mem_ready_i) state_q <= FillWait;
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
                                valid0_q[meta_wa] <= 1;
                                tags0[set_index] <= tag;
                            end else begin
                                valid1_q[meta_wa] <= 1;
                                tags1[set_index] <= tag;
                            end
                        end
                        lru_q[meta_wa] <= !way_q;
                        state_q <= Idle;
                    end else begin
                        beat_q <= beat_q + 1'b1;
                        state_q <= BurstRead && burst_q ? FillWait : FillSend;
                    end
                end
                Response: if (rsp_ready_i) state_q <= Idle;
                Scan: begin
                    if (maint_global_i || overlap0) valid0_q[meta_wa] <= 0;
                    if (maint_global_i || overlap1) valid1_q[meta_wa] <= 0;
                    if (scan_q == SetBits'(Sets-1)) state_q <= MaintDone;
                    else scan_q <= scan_q + 1'b1;
                end
                MaintDone: if (!maint_i) state_q <= Idle;
                default: state_q <= Idle;
            endcase
            if (accept) begin
                addr_q <= req_addr_i;
                write_data_q <= req_data_i;
                mask_q <= req_mask_i;
                id_q <= req_id_i;
                write_q <= 0;
                cached_q <= req_cached_i;
                burst_q <= BurstRead && req_burst_i;
                reject_q <= req_error_i;
                error_q <= 0;
                hit_q <= 0;
                state_q <= Lookup;
            end
        end
    end
    initial begin
        if (!ReadOnly || DataWidth != 64 || IdWidth != 1 || ErrorWidth != 2)
            $fatal(1,"I pipeline supports only the existing readonly I64 interface");
        if ((DataWidth != 32 && DataWidth != 64) || LineBytes < BeatBytes*2 ||
            (LineBytes & (LineBytes-1)) != 0 || Sets < 2 || (Sets & (Sets-1)) != 0)
            $fatal(1,"Unsupported cache geometry");
    end
`ifndef SYNTHESIS
    always @(posedge clk_i) if (!rst_i) begin
        if (used_q > 4 || response_count_q > used_q ||
            (enqueue && response_count_q == 4 && !consume_queue))
            $fatal(1,"ICACHE_RESPONSE_CREDIT");
        if (bypass && rsp_valid_o && (rsp_data_o !== (hit0 ? read0_q : read1_q) || rsp_id_o !== id_q))
            $fatal(1,"ICACHE_FASTHIT_PAYLOAD");
        if (state_q inside {Lookup,Send,Wait,FillSend,FillWait}) begin
            if (used_q != response_count_q + 1)
                $fatal(1,"ICACHE_LOOKUP_RESERVATION");
        end else if (used_q != response_count_q)
            $fatal(1,"ICACHE_IDLE_RESERVATION");
    end
    always @(posedge clk_i) if (!rst_i && mem_valid_i && mem_ready_o && mem_id_i !== id_q)
        $fatal(1,"CACHE_BACKEND_ID_MISMATCH");
    always @(posedge clk_i) if (!rst_i && mem_burst_o && beat_q != 0) $fatal(1,"CACHE_BURST_NOT_LINE_START");
`endif
endmodule
