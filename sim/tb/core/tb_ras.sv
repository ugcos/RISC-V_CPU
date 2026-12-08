`timescale 1ns/1ps
module tb_ras;
  parameter integer Depth=4;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1,clear=0,train=0;
  logic [31:0] pc=0,target=0,insn=0,query=0;
  wire taken,slot;
  wire [31:0] prediction;
  integer checks=0;
  branch_predictor #(.RasDepth(Depth)) u_dut(.clk_i(clk),.rst_i(rst),.clear_i(clear),
    .query_pc_i(query),.taken_o(taken),.slot_o(slot),.target_o(prediction),.train_i(train),
    .is_control_i(1'b1),.is_conditional_i(1'b0),.actual_taken_i(1'b1),
    .train_pc_i(pc),.actual_next_i(target),.train_insn_i(insn));
  task automatic update(input [31:0] address,destination,encoding);
    @(negedge clk);train=1;pc=address;target=destination;insn=encoding;
    @(posedge clk);#1;@(negedge clk);train=0;
  endtask
  task automatic check(input [31:0] expected);
    query=32'h278;#1;
    if(!taken || slot || prediction!==expected)
      $fatal(1,"RAS target got=%h expected=%h depth=%0d",prediction,expected,Depth);
    checks++;
  endtask
  initial begin
    repeat(2) @(negedge clk);rst=0;
    // Underflow falls back to the actual BTB target, no speculative pop.
    update(32'h278,32'hdead0000,32'h00008067);check(32'hdead0000);
    // jal x1 pushes PC+4; a return query uses it without changing the stack.
    update(32'h100,32'h200,32'h000000ef);check(Depth==0 ? 32'hdead0000:32'h104);
    repeat(3) check(Depth==0 ? 32'hdead0000:32'h104);
    // jal x5 also pushes. Return retires and pops one saved return address.
    update(32'h108,32'h300,32'h000002ef);check(Depth==0 ? 32'hdead0000:32'h10c);
    update(32'h278,32'h10c,32'h00028067);check(Depth==0 ? 32'h10c:32'h104);
    update(32'h278,32'h104,32'h00008067);check(32'h104);
    // Overflow drops oldest, then bounded pops eventually underflow.
    for(int n=0;n<Depth+2;n++) update(32'h300+32'(n*8),32'h500,32'h000000ef);
    if(Depth!=0) for(int n=0;n<Depth;n++) begin
      check(32'h304+32'((Depth+1-n)*8));
      update(32'h278,32'hdead0000,32'h00008067);
    end
    // One more actual return tests underflow also when the RAS is disabled.
    update(32'h278,32'hdead0000,32'h00008067);
    check(32'hdead0000);
    // rs1=x1/rd=x5 pop then push (coroutine); same-link only pushes.
    update(32'h100,32'h300,32'h000000ef);
    update(32'h108,32'h400,32'h000082e7);check(Depth==0 ? 32'hdead0000:32'h10c);
    update(32'h110,32'h500,32'h000080e7);check(Depth==0 ? 32'hdead0000:32'h114);
    update(32'h278,32'hdead0000,32'h00008067);check(Depth==0 ? 32'hdead0000:32'h10c);
    // Clear beats simultaneous retired training, including overwritten content.
    @(negedge clk);clear=1;train=1;pc=32'h100;insn=32'h000000ef;
    @(posedge clk);#1;@(negedge clk);clear=0;train=0;
    update(32'h278,32'hdead0000,32'h00008067);check(32'hdead0000);
    $display("V2_PASS checks=%0d",checks);$finish;
  end
endmodule
module tb_ras_off;tb_ras #(.Depth(0)) u_test();endmodule
module tb_ras8;tb_ras #(.Depth(8)) u_test();endmodule
