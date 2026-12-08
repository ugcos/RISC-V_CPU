// Eight opaque instruction identities. Retain includes ALL live/ref/drain users.
// No same-edge reuse of released tags. Exhaustion must not stop completions.
module owner_pool (
  input wire clk_i,
  input wire rst_i,
  input wire [7:0] retain_i,
  input wire request_i,
  input wire [1:0] count_i,
  output logic ready_o,
  output logic [2:0] tag_o [2],
  output logic [7:0] busy_o
);
  logic [7:0] busy_q, allocation;
  integer available;
  assign busy_o=busy_q;
  always_comb begin
    allocation=8'b0; available=0;
    tag_o[0]=3'b0; tag_o[1]=3'b0;
    for(int n=0;n<8;n++) begin
      if(!busy_q[n]) begin
        if(available<2) tag_o[available]=3'(n);
        available++;
      end
    end
    ready_o=!rst_i && count_i<=2 && available>=int'(count_i);
    if(request_i && ready_o) begin
      if(count_i>=1) allocation[tag_o[0]]=1'b1;
      if(count_i==2) allocation[tag_o[1]]=1'b1;
    end
  end
  always_ff @(posedge clk_i) begin
    if(rst_i) busy_q<=8'b0;
    else busy_q<=retain_i|allocation;
  end
  // synthesis translate_off
  always @(posedge clk_i) if(!rst_i) begin
    if((retain_i & ~busy_q)!=0) $fatal(1,"owner reference to unallocated tag");
    if(request_i && count_i>2) $fatal(1,"owner invalid request count");
  end
  // synthesis translate_on
endmodule
