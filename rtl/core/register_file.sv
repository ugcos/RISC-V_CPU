// FF 4R2W interface, contracts/core.md C2. No reset of x1..x31 data.
module register_file (
  input logic clk_i,
  input wire [4:0] rs_addr_i [4],
  output logic [31:0] rs_data_o [4],
  input logic [1:0] we_i,
  input wire [4:0] rd_addr_i [2],
  input wire [31:0] rd_data_i [2]
);
  logic [31:0] registers_q [1:31];

  always_ff @(posedge clk_i) begin
    if (we_i[0] && rd_addr_i[0] != 5'b0)
      registers_q[rd_addr_i[0]] <= rd_data_i[0];
    if (we_i[1] && rd_addr_i[1] != 5'b0)
      registers_q[rd_addr_i[1]] <= rd_data_i[1];
  end

  for (genvar r = 0; r < 4; r++) begin : gen_read
    always_comb begin
      rs_data_o[r] = 32'b0;
      if (rs_addr_i[r] != 5'b0) begin
        rs_data_o[r] = registers_q[rs_addr_i[r]];
        // This is retirement write-through, not execution result forwarding.
        if (we_i[0] && rd_addr_i[0] == rs_addr_i[r]) rs_data_o[r] = rd_data_i[0];
        if (we_i[1] && rd_addr_i[1] == rs_addr_i[r]) rs_data_o[r] = rd_data_i[1];
      end
    end
  end

  // synthesis translate_off
  always @(posedge clk_i) begin
    if (we_i == 2'b11 && rd_addr_i[0] != 5'b0 && rd_addr_i[0] == rd_addr_i[1])
      $fatal(1, "RF duplicate architectural destination");
  end
  // synthesis translate_on
endmodule
