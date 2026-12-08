// Pure EX Owner-bound operand completion; C8. No added state or pipeline cycle.
module ex_operand_capture #(
    parameter bit RegisteredBranchKill = 1
) (
    input  logic [31:0] captured_a_i,
    input  logic [31:0] captured_b_i,
    input  logic        captured_a_ready_i,
    input  logic        captured_b_ready_i,
    input  logic [2:0]  captured_a_owner_i,
    input  logic [2:0]  captured_b_owner_i,
    input  cpu_types_pkg::instruction_kind_e kind_i,
    input  logic        fault_i,
    input  logic [3:0]  producer_valid_i,
    input  logic [3:0]  producer_ready_i,
    input  logic [3:0]  producer_fault_i,
    input  wire  [2:0]  producer_owner_i [4],
    input  wire  [31:0] producer_value_i [4],
    output logic [31:0] a_o,
    output logic [31:0] b_o,
    output logic        a_ready_o,
    output logic        b_ready_o,
    output logic        operands_ready_o
);
    import cpu_types_pkg::*;

    // Binding is already fixed at Issue. Match Owner, never search by rd again.
    // Keep the original readiness as the guard for every producer; normal CPU
    // Owners are unique, while an invalid duplicate still keeps legacy priority.
    always_comb begin
        a_o = captured_a_i;
        b_o = captured_b_i;
        a_ready_o = captured_a_ready_i;
        b_ready_o = captured_b_ready_i;
        for (int p = 0; p < 4; p++) begin
            if (producer_valid_i[p] && producer_ready_i[p] && !producer_fault_i[p]) begin
                if (!captured_a_ready_i && producer_owner_i[p] == captured_a_owner_i) begin
                    a_o = producer_value_i[p];
                    a_ready_o = 1;
                end
                if (!captured_b_ready_i && producer_owner_i[p] == captured_b_owner_i) begin
                    b_o = producer_value_i[p];
                    b_ready_o = 1;
                end
            end
        end
        operands_ready_o = (a_ready_o && b_ready_o) || fault_i;
        if (!RegisteredBranchKill && (kind_i == KindBranch || kind_i == KindJalr)) begin
            operands_ready_o = (captured_a_ready_i && captured_b_ready_i) || fault_i;
        end
    end
endmodule
