// T077 store buffer at the memory-side D boundary (contract: ../../CONTRACT.md).
// An aligned store wholly inside [Base, Limit) is ordinary RAM that cannot fault;
// it is accepted into a FIFO and answered next cycle with error=0. Buffered
// entries drain in order through the same single-outstanding downstream port.
// A RAM load waits while any entry holds the same word (no forwarding); every
// other access (MMIO, uncached, out of range) waits until the FIFO is empty.
// Entries == 0 is pure wiring.
module store_buffer #(
    parameter integer Entries = 4,
    parameter logic [31:0] Base = 32'h80000000, Limit = 32'h80007fe0
) (
    input  wire clk_i, rst_i,
    // CPU side
    input  wire u_valid_i, output wire u_ready_o,
    input  wire [31:0] u_addr_i, u_data_i, input wire u_write_i,
    input  wire [3:0] u_mask_i, input wire [1:0] u_size_i, input wire [2:0] u_owner_i,
    output wire u_valid_o, input wire u_ready_i,
    output wire [31:0] u_data_o, output wire u_error_o, output wire [2:0] u_owner_o,
    // memory side
    output wire n_valid_o, input wire n_ready_i,
    output wire [31:0] n_addr_o, n_data_o, output wire n_write_o,
    output wire [3:0] n_mask_o, output wire [1:0] n_size_o, output wire [2:0] n_owner_o,
    input  wire n_valid_i, output wire n_ready_o,
    input  wire [31:0] n_data_i, input wire n_error_i, input wire [2:0] n_owner_i,
    output wire drained_o,
    // T081-A2: the current memory-side request is a buffered-store drain (not a CPU pass-through).
    output wire n_drain_o,
    // T081-A2b: no buffered entry (registered); a CPU request outside RAM can only pass while this is set.
    output wire n_empty_o
);
    if (Entries == 0) begin : g_wire
        assign n_valid_o = u_valid_i;
        assign u_ready_o = n_ready_i;
        assign n_addr_o = u_addr_i;
        assign n_data_o = u_data_i;
        assign n_write_o = u_write_i;
        assign n_mask_o = u_mask_i;
        assign n_size_o = u_size_i;
        assign n_owner_o = u_owner_i;
        assign u_valid_o = n_valid_i;
        assign n_ready_o = u_ready_i;
        assign u_data_o = n_data_i;
        assign u_error_o = n_error_i;
        assign u_owner_o = n_owner_i;
        assign drained_o = 1'b1;
        assign n_drain_o = 1'b0;
        assign n_empty_o = 1'b1;
    end else begin : g_buffer
        localparam integer PointerBits = Entries > 1 ? $clog2(Entries) : 1;
        localparam integer CountBits = $clog2(Entries + 1);
        typedef enum logic [1:0] {None, Pass, Drain} kind_t;
        logic [29:0] word_q [Entries];
        logic [31:0] data_q [Entries];
        logic [3:0] mask_q [Entries];
        logic [1:0] size_q [Entries];
        logic [2:0] owner_q [Entries];
        logic [Entries-1:0] valid_q, valid_d;
        logic [PointerBits-1:0] head_q, tail_q;
        logic [CountBits-1:0] count_q;
        kind_t kind_q;
        logic answer_q;
        logic [2:0] answer_owner_q;

        wire in_ram = u_addr_i >= Base && u_addr_i < Limit;
        wire buffered = u_write_i && in_ram;
        logic conflict;
        always_comb begin
            conflict = 1'b0;
            for (int e = 0; e < Entries; e++)
                if (valid_q[e] && word_q[e] == u_addr_i[31:2]) conflict = 1'b1;
        end
        wire empty = count_q == 0;
        wire full = count_q == CountBits'(Entries);
        // Pass-through order: RAM loads only wait for a same-word entry;
        // anything else is ordered behind every buffered store.
        wire pass_allowed = !buffered && (in_ram ? !conflict : empty);
        wire pass_valid = u_valid_i && pass_allowed;
        wire drain_valid = !empty && !pass_valid;
        wire answer_free = !answer_q || u_ready_i;
        assign u_ready_o = !rst_i && (buffered ? (!full && answer_free) : (pass_allowed && n_ready_i));
        wire buffer_fire = u_valid_i && u_ready_o && buffered;

        assign n_valid_o = !rst_i && (pass_valid || drain_valid);
        assign n_drain_o = !pass_valid;
        assign n_empty_o = empty;
        assign n_addr_o = pass_valid ? u_addr_i : {word_q[head_q], 2'b0};
        assign n_data_o = pass_valid ? u_data_i : data_q[head_q];
        assign n_write_o = pass_valid ? u_write_i : 1'b1;
        assign n_mask_o = pass_valid ? u_mask_i : mask_q[head_q];
        assign n_size_o = pass_valid ? u_size_i : size_q[head_q];
        assign n_owner_o = pass_valid ? u_owner_i : owner_q[head_q];
        wire n_fire = n_valid_o && n_ready_i;
        wire drain_fire = n_fire && !pass_valid;

        // A pass-through response belongs to the CPU; a drain response is absorbed.
        assign n_ready_o = !rst_i && (kind_q == Drain || (kind_q == Pass && u_ready_i && !answer_q));
        assign u_valid_o = !rst_i && (answer_q || (kind_q == Pass && n_valid_i));
        assign u_data_o = answer_q ? 32'b0 : n_data_i;
        assign u_error_o = answer_q ? 1'b0 : n_error_i;
        assign u_owner_o = answer_q ? answer_owner_q : n_owner_i;
        wire n_consume = n_valid_i && n_ready_o;
        assign drained_o = empty && kind_q != Drain;
        // Whole-vector next state: one write per edge (PDS rejects multi-write RAM inference).
        always_comb begin
            valid_d = valid_q;
            if (drain_fire) valid_d[head_q] = 1'b0;
            if (buffer_fire) valid_d[tail_q] = 1'b1;
        end

        always_ff @(posedge clk_i) begin
            if (rst_i) begin
                valid_q <= '0;
                head_q <= '0;
                tail_q <= '0;
                count_q <= '0;
                kind_q <= None;
                answer_q <= 1'b0;
                answer_owner_q <= '0;
            end else begin
                if (n_fire) kind_q <= pass_valid ? Pass : Drain;
                else if (n_consume) kind_q <= None;
                if (answer_q && u_ready_i) answer_q <= 1'b0;
                if (buffer_fire) begin
                    answer_q <= 1'b1;
                    answer_owner_q <= u_owner_i;
                    word_q[tail_q] <= u_addr_i[31:2];
                    data_q[tail_q] <= u_data_i;
                    mask_q[tail_q] <= u_mask_i;
                    size_q[tail_q] <= u_size_i;
                    owner_q[tail_q] <= u_owner_i;
                    tail_q <= tail_q == PointerBits'(Entries - 1) ? '0 : tail_q + 1'b1;
                end
                if (drain_fire) begin
                    head_q <= head_q == PointerBits'(Entries - 1) ? '0 : head_q + 1'b1;
                end
                valid_q <= valid_d;
                count_q <= count_q + CountBits'(buffer_fire) - CountBits'(drain_fire);
            end
        end
        // synthesis translate_off
        initial if (Base[1:0] != 0 || Limit[1:0] != 0 || Limit <= Base)
            $fatal(1, "store buffer range must be word aligned and non-empty");
        always @(posedge clk_i) if (!rst_i) begin
            if (n_fire && kind_q != None && !n_consume) $fatal(1, "SB downstream accepted a second request");
            if (n_valid_i && kind_q == None) $fatal(1, "SB response without request");
            if (answer_q && kind_q == Pass && n_valid_i) $fatal(1, "SB two CPU responses at once");
            if (n_consume && kind_q == Drain && n_error_i) $fatal(1, "SB ordinary RAM store drain faulted");
            if (buffer_fire && u_addr_i[1:0] != 0 && u_size_i == 2) $fatal(1, "SB misaligned word store");
        end
        // synthesis translate_on
    end
endmodule
