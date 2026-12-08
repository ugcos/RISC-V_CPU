// Pure age-ordered WB prefix policy; payload and architectural side effects remain in cpu.
module retire_prefix (
    input  logic [1:0]  wb_valid_i,
    input  logic [1:0]  wb_done_i,
    input  logic [1:0]  wb_fault_i,
    input  wire  [31:0] wb_pc_i [2],
    input  wire  [4:0]  wb_cause_i [2],
    input  wire  [31:0] wb_tval_i [2],
    output logic [1:0]  retire_valid_o,
    output logic       blocked_o,
    output logic       partial_fault_o,
    output logic       sync_trap_o,
    output logic [31:0] trap_pc_o,
    output logic [31:0] trap_cause_o,
    output logic [31:0] trap_tval_o,
    output logic [1:0]  retire_count_o
);
    integer retired_this_edge;
    always_comb begin
        retire_valid_o = 2'b0;
        blocked_o = 1'b0;
        partial_fault_o = 1'b0;
        sync_trap_o = 1'b0;
        trap_pc_o = 32'b0;
        trap_cause_o = 32'b0;
        trap_tval_o = 32'b0;
        retire_count_o = 2'b0;
        retired_this_edge = 0;
        for (int n = 0; n < 2; n++) begin
            if (wb_valid_i[n] && !blocked_o) begin
                if (wb_fault_i[n]) begin
                    if (retired_this_edge != 0) begin
                        partial_fault_o = 1'b1;
                    end else begin
                        sync_trap_o = 1'b1;
                        trap_pc_o = wb_pc_i[n];
                        trap_cause_o = {27'b0, wb_cause_i[n]};
                        trap_tval_o = wb_tval_i[n];
                    end
                    blocked_o = 1'b1;
                end else if (!wb_done_i[n]) begin
                    blocked_o = 1'b1;
                end else begin
                    retire_valid_o[n] = 1'b1;
                    retired_this_edge++;
                end
            end
        end
        retire_count_o = 2'(retired_this_edge);
    end
endmodule
