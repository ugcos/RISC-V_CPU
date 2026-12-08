`timescale 1ns/1ps
module tb_branch_predictor;
 logic clk=0;
 always #5 clk=~clk;
 logic rst=1,clear=0,train=0,control=1,conditional=1,taken=1;
 logic [31:0] pc=0,next_pc=0,query=0;
 wire prediction,slot;
 wire [31:0] target;
 integer checks=0;
 branch_predictor u_dut(.clk_i(clk),.rst_i(rst),.clear_i(clear),.query_pc_i(query),
   .taken_o(prediction),.slot_o(slot),.target_o(target),.train_i(train),
   .is_control_i(control),.is_conditional_i(conditional),.actual_taken_i(taken),.train_pc_i(pc),.actual_next_i(next_pc),
   .train_insn_i(32'b0));
 task automatic update(input [31:0] addr,dest,input logic cond,actual,is_control);
   @(negedge clk);train=1;pc=addr;next_pc=dest;conditional=cond;taken=actual;control=is_control;
   @(posedge clk);#1;@(negedge clk);train=0;
 endtask
 task automatic check(input [31:0] addr,input logic predict,input [31:0] dest,input logic position);
   query=addr;#1;
   if(prediction!==predict||(predict&&(target!==dest||slot!==position))) $fatal(1,"predictor pc=%h taken=%b wanted=%b target=%h",addr,prediction,predict,target);
   checks++;
 endtask
 initial begin
   repeat(2) @(negedge clk);rst=0;
   check(32'h100,0,0,0);
   update(32'h100,32'h80,1,1,1);check(32'h100,1,32'h80,0);check(32'h104,0,0,0);
   update(32'h100,32'h104,1,0,1);check(32'h100,0,0,0);
   update(32'h100,32'h80,1,1,1);update(32'h100,32'h80,1,1,1);
   update(32'h100,32'h104,1,0,1);check(32'h100,1,32'h80,0);
   update(32'h100,32'h104,1,0,1);check(32'h100,0,0,0);
   update(32'h104,32'h280,0,1,1);check(32'h100,1,32'h280,1);check(32'h104,1,32'h280,1);
   update(32'h184,32'h380,0,1,1);check(32'h104,0,0,0);check(32'h180,1,32'h380,1);
   update(32'h184,32'h188,0,0,0);check(32'h180,0,0,0);
   update(32'h200,32'h400,0,1,1);clear=1;@(posedge clk);#1;@(negedge clk);clear=0;check(32'h200,0,0,0);
   $display("V2_PASS checks=%0d",checks);$finish;
 end
endmodule
