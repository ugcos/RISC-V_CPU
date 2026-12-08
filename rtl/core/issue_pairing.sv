// Issue eligibility policy only. Global acceptance and slot capture remain in cpu.
module issue_pairing #(
    parameter bit DualIssue = 1,
    parameter bit BranchAluPair = 1,
    parameter bit AluBranchPair = 0
) (
    input  wire cpu_types_pkg::decoded_t decoded_i [2],
    input  logic [1:0]  fetch_valid_i,
    input  logic [1:0]  fetch_error_i,
    input  wire  [31:0] fetch_pc_i [2],
    input  wire  [31:0] fetch_next_i [2],
    input  logic [3:0]  source_ok_i,
    output logic       head_serial_o,
    output logic       pair_ok_o,
    output logic [1:0] issue_count_o
);
    import cpu_types_pkg::*;

    always_comb begin
        head_serial_o = decoded_i[0].kind == KindCsr || decoded_i[0].kind == KindSystem ||
            decoded_i[0].kind == KindAmo;
        pair_ok_o = DualIssue && fetch_valid_i[1] && !fetch_error_i[1] &&
            !decoded_i[1].illegal && (decoded_i[1].kind == KindAlu ||
            (AluBranchPair && decoded_i[0].kind == KindAlu && decoded_i[1].kind == KindBranch)) &&
            fetch_pc_i[1] == fetch_pc_i[0] + 4 && fetch_next_i[0] == fetch_pc_i[1] &&
            !fetch_error_i[0] && !decoded_i[0].illegal && !head_serial_o &&
            (decoded_i[0].kind == KindAlu || decoded_i[0].kind == KindLoad ||
            decoded_i[0].kind == KindStore || decoded_i[0].kind == KindM ||
            (BranchAluPair && decoded_i[0].kind == KindBranch)) &&
            source_ok_i[2] && source_ok_i[3];
        // Same-group RAW and WAW are disallowed; captured WAR remains legal.
        if (decoded_i[0].write_rd && decoded_i[0].rd != 0 &&
            ((decoded_i[1].use_rs1 && decoded_i[1].rs1 == decoded_i[0].rd) ||
            (decoded_i[1].use_rs2 && decoded_i[1].rs2 == decoded_i[0].rd) ||
            (decoded_i[1].write_rd && decoded_i[1].rd == decoded_i[0].rd))) begin
            pair_ok_o = 0;
        end
        issue_count_o = pair_ok_o ? 2 : 1;
    end
endmodule
