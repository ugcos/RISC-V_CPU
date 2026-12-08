// Combinational integer datapath. Interface: contracts/core.md C2.
module alu (
  input  logic [3:0]  op_i,
  input  logic [31:0] a_i,
  input  logic [31:0] b_i,
  output logic [31:0] result_o,
  output logic        legal_o
);
  always_comb begin
    result_o = 32'b0;
    legal_o = 1'b1;
    case (op_i)
      4'd0: result_o = a_i + b_i;
      4'd1: result_o = a_i - b_i;
      4'd2: result_o = a_i << b_i[4:0];
      4'd3: result_o = {31'b0, $signed(a_i) < $signed(b_i)};
      4'd4: result_o = {31'b0, a_i < b_i};
      4'd5: result_o = a_i ^ b_i;
      4'd6: result_o = a_i >> b_i[4:0];
      4'd7: result_o = $signed(a_i) >>> b_i[4:0];
      4'd8: result_o = a_i | b_i;
      4'd9: result_o = a_i & b_i;
      4'd10: result_o = b_i;
      default: legal_o = 1'b0;
    endcase
  end
endmodule
