`timescale 1ns/1ps
// Literal RV32M expectations plus accept-to-response and capacity boundaries.
module tb_muldiv_latency;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1,valid=0,ready_result=0,kill=0;
  logic [2:0] owner=0,operation=0,kill_owner=0;
  wire ready,valid_result,busy,div_block;
  wire [2:0] result_owner;
  wire [31:0] result;
  integer checks=0;
  muldiv u_dut(.clk_i(clk),.rst_i(rst),.req_valid_i(valid),.req_ready_o(ready),
    .req_owner_i(owner),.req_op_i(operation),.req_a_i(32'h80000000),.req_b_i(32'hffffffff),
    .rsp_valid_o(valid_result),.rsp_ready_i(ready_result),.rsp_owner_o(result_owner),
    .rsp_result_o(result),.kill_valid_i(kill),.kill_owner_i(kill_owner),
    .busy_o(busy),.div_block_o(div_block));
  task automatic multiply(input [2:0] op,input [31:0] expected_value,input bit cancel);
    @(negedge clk);valid=1;operation=op;owner=owner+1'b1;ready_result=0;
    #1;if(!ready) $fatal(1,"MUL capacity unavailable at start");
    @(posedge clk);#1;
    if(!valid_result || result!==expected_value || result_owner!==owner)
      $fatal(1,"MUL registered response missing after accept op=%0d",op);
    if(!busy || ready || div_block) $fatal(1,"MUL registered capacity/status");checks+=2;
    @(negedge clk);valid=0;
    repeat(3) begin
      @(posedge clk);#1;
      if(!valid_result || result!==expected_value || result_owner!==owner || ready)
        $fatal(1,"MUL holding changed while stalled");checks++;
    end
    @(negedge clk);ready_result=1;kill=cancel;kill_owner=owner;#1;
    if(cancel && valid_result) $fatal(1,"MUL cancel lost to response consume");
    @(posedge clk);#1;
    if(busy || valid_result) $fatal(1,"MUL capacity not released once");checks++;
    @(negedge clk);ready_result=0;kill=0;
  endtask
  initial begin
    repeat(2) @(negedge clk);rst=0;
    multiply(0,32'h80000000,0);
    multiply(1,32'h00000000,0);
    multiply(2,32'h80000000,0);
    multiply(3,32'h7fffffff,0);
    multiply(0,32'h80000000,1);
    $display("V2_PASS checks=%0d registered_mul_response=1 capacity=1",checks);$finish;
  end
  initial begin #2000;$fatal(1,"MUL latency test timeout");end
endmodule
