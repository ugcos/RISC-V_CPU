// Producers MUST be oldest->youngest: WB L0/L1, MEM L0/L1, EX L0/L1.
// Capturing consumers bind once; this is only the issue-time selection.
module operand_resolver (
  input wire [4:0] source_addr_i [4],
  input wire [31:0] rf_value_i [4],
  input wire [5:0] producer_valid_i,
  input wire [5:0] producer_ready_i,
  input wire [5:0] producer_fault_i,
  input wire [4:0] producer_rd_i [6],
  input wire [2:0] producer_owner_i [6],
  input wire [31:0] producer_value_i [6],
  output logic [3:0] ready_o,
  output logic [3:0] bound_o,
  output logic [2:0] owner_o [4],
  output logic [31:0] value_o [4]
);
  always_comb begin
    ready_o=4'b1111; bound_o=4'b0;
    for(int s=0;s<4;s++) begin
      owner_o[s]=3'b0;
      value_o[s]=source_addr_i[s]==0 ? 32'b0:rf_value_i[s];
      for(int p=0;p<6;p++) begin
        if(source_addr_i[s]!=0 && producer_valid_i[p] &&
           producer_rd_i[p]!=0 && producer_rd_i[p]==source_addr_i[s]) begin
          bound_o[s]=1'b1;
          owner_o[s]=producer_owner_i[p];
          ready_o[s]=producer_ready_i[p] && !producer_fault_i[p];
          value_o[s]=ready_o[s] ? producer_value_i[p]:32'b0;
        end
      end
    end
  end
endmodule
