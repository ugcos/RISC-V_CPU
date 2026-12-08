// Same-edge WB retirement data path. No storage or bus request generation.
module wb_retirement (
    input  wire cpu_types_pkg::pipeline_slot_t wb_i [2],
    input  logic [63:0] order_i,
    input  logic [31:0] boundary_i,
    output cpu_types_pkg::retirement_t retire_o [2],
    output logic [1:0] write_enable_o,
    output logic [4:0] write_addr_o [2],
    output logic [31:0] write_data_o [2],
    output logic [1:0] retire_count_o,
    output logic [63:0] order_o,
    output logic [31:0] boundary_o,
    output wire blocked_o,
    output wire partial_fault_o,
    output wire sync_trap_o,
    output wire [31:0] trap_pc_o,
    output wire [31:0] trap_cause_o,
    output wire [31:0] trap_tval_o
);
    import cpu_types_pkg::*;
    wire [1:0] prefix_valid;
    wire [31:0] pc [2], tval [2];
    wire [4:0] cause [2];
    integer prefix_offset;
    for (genvar n = 0; n < 2; n++) begin : gen_prefix_fields
        assign pc[n] = wb_i[n].pc;
        assign cause[n] = wb_i[n].cause;
        assign tval[n] = wb_i[n].tval;
    end
    retire_prefix u_prefix (
        .wb_valid_i({wb_i[1].valid, wb_i[0].valid}),
        .wb_done_i({wb_i[1].done, wb_i[0].done}),
        .wb_fault_i({wb_i[1].fault, wb_i[0].fault}),
        .wb_pc_i(pc), .wb_cause_i(cause), .wb_tval_i(tval),
        .retire_valid_o(prefix_valid), .blocked_o(blocked_o),
        .partial_fault_o(partial_fault_o), .sync_trap_o(sync_trap_o),
        .trap_pc_o(trap_pc_o), .trap_cause_o(trap_cause_o), .trap_tval_o(trap_tval_o),
        .retire_count_o(retire_count_o)
    );
    always_comb begin
        retire_o = '{default:retirement_t'('0)};
        write_enable_o = 0;
        write_addr_o = '{default:0};
        write_data_o = '{default:0};
        boundary_o = boundary_i;
        order_o = order_i + 64'(retire_count_o);
        prefix_offset = 0;
        for (int n = 0; n < 2; n++) begin
            if (prefix_valid[n]) begin
                retire_o[n].valid = 1;
                retire_o[n].order = order_i + 64'(prefix_offset);
                retire_o[n].pc = wb_i[n].pc;
                retire_o[n].insn = wb_i[n].insn;
                retire_o[n].rd = wb_i[n].dec.write_rd ? wb_i[n].dec.rd : 5'b0;
                retire_o[n].value = retire_o[n].rd != 0 ? wb_i[n].result : 32'b0;
                retire_o[n].next_pc = wb_i[n].next_pc;
                retire_o[n].mem_addr = wb_i[n].address;
                retire_o[n].mem_rdata = wb_i[n].raw_read;
                if (wb_i[n].dec.kind == KindLoad) begin
                    retire_o[n].mem_rmask = (wb_i[n].dec.function3[1:0] == 0 ? 4'b1 :
                        wb_i[n].dec.function3[1:0] == 1 ? 4'b11 : 4'b1111) << wb_i[n].address[1:0];
                end
                if (wb_i[n].dec.kind == KindStore) begin
                    retire_o[n].mem_wmask = (wb_i[n].dec.function3[1:0] == 0 ? 4'b1 :
                        wb_i[n].dec.function3[1:0] == 1 ? 4'b11 : 4'b1111) << wb_i[n].address[1:0];
                    retire_o[n].mem_wdata = wb_i[n].b << {wb_i[n].address[1:0], 3'b0};
                end
                // A extension (word, aligned): LR reads, SC writes only on success (rd=0),
                // AMO reads and writes b (the combined value, see cpu.sv).
                if (wb_i[n].dec.kind == KindAmo) begin
                    retire_o[n].mem_rmask = wb_i[n].insn[31:27] != 5'b00011 ? 4'b1111 : 4'b0;
                    retire_o[n].mem_wmask = wb_i[n].insn[31:27] == 5'b00010 ? 4'b0 :
                        (wb_i[n].insn[31:27] == 5'b00011 && wb_i[n].result != 0) ? 4'b0 : 4'b1111;
                    retire_o[n].mem_wdata = wb_i[n].b;
                end
                write_enable_o[n] = retire_o[n].rd != 0;
                write_addr_o[n] = retire_o[n].rd;
                write_data_o[n] = retire_o[n].value;
                prefix_offset++;
                boundary_o = wb_i[n].next_pc;
            end
        end
    end
endmodule
