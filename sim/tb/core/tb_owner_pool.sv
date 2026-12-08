`timescale 1ns/1ps
module tb_owner_pool;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1, request=0;
  logic [7:0] retain=0;
  logic [1:0] count=0;
  wire ready;
  wire [2:0] tags[2];
  wire [7:0] busy;
  logic [7:0] oracle=0;
  integer checks=0;
  owner_pool u_dut(.clk_i(clk),.rst_i(rst),.retain_i(retain),.request_i(request),
    .count_i(count),.ready_o(ready),.tag_o(tags),.busy_o(busy));
  task automatic cycle(input [7:0] keep, input logic req, input [1:0] amount);
    logic [7:0] next_mask, allocation;
    integer free_count;
    @(negedge clk); retain=keep; request=req; count=amount;
    #1;
    free_count=0;
    for(int n=0;n<8;n++) if(!oracle[n]) free_count++;
    if(ready !== (free_count>=int'(amount))) $fatal(1,"owner ready/exhaustion");
    allocation=0;
    if(req && ready) for(int n=0;n<int'(amount);n++) begin
      if(oracle[tags[n]] || allocation[tags[n]]) $fatal(1,"owner alias/recycle too early");
      allocation[tags[n]]=1;
    end
    next_mask=keep|allocation;
    @(posedge clk); #1;
    if(busy!==next_mask) $fatal(1,"owner retention/allocation expected=%h got=%h",next_mask,busy);
    oracle=next_mask; checks++;
  endtask
  initial begin
    repeat(2) @(negedge clk);
    rst=0;
    cycle(0,1,2);
    cycle(oracle,1,2); cycle(oracle,1,2); cycle(oracle,1,2);
    cycle(oracle,1,1); // full: no allocation
    cycle(8'hfe,1,1); // released tag unavailable until following edge
    cycle(oracle,1,1);
    // Preserve oldest tag as a cancelled late M/drain reference across churn.
    cycle(8'h01,0,0);
    for(int n=0;n<2000;n++) begin
      cycle(8'h01,1,2);
      cycle(oracle,0,0);
      cycle(8'h01,0,0);
    end
    cycle(0,0,0); cycle(0,1,2);
    if($test$plusargs("negative")) begin
      @(negedge clk); retain=8'hff; request=0;
      @(posedge clk); #1; $fatal(1,"owner missing invalid-reference assertion");
    end
    $display("V2_PASS checks=%0d",checks); $finish;
  end
endmodule
