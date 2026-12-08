`timescale 1ns/1ps
// Exact6000 image boot/initialization prefix; stops BEFORE first mcycle read.
// Timer values are intentionally not fabricated to match an ISS instruction clock.
module tb_coremark_prefix_iss;
 import cpu_types_pkg::*;
 tb_coremark #(.BtbEntries(32),.RasDepth(8)) u_test();
 // Match Spike's concrete architectural initial GPR assignment. The actual
 // CPU deliberately has no data reset; this is a single legal test initial
 // state, NOT a new hardware guarantee and NOT X-normalization in comparison.
 initial for(int r=1;r<32;r++)u_test.u_cpu.u_rf.registers_q[r]=32'b0;
 integer order=0;
 always @(posedge u_test.clk) if(!u_test.rst)begin
  if(u_test.trapped)$fatal(1,"6000 image prefix Trap");
  for(int n=0;n<2;n++)if(u_test.retired[n].valid)begin
   if(u_test.retired[n].insn[6:0]==7'h73 && u_test.retired[n].insn[31:20]==12'hb00)begin
    if(order<1000)$fatal(1,"6000prefix insufficient observations");
    $display("V2_PREFIX_STOP pc=%08h excludes_mcycle=1",u_test.retired[n].pc);
    $display("V2_PASS checks=%0d",order);$finish;
   end
   $display("V2_RETIRE %0d %08h %08h %0d %08h %08h",order,u_test.retired[n].pc,u_test.retired[n].insn,u_test.retired[n].rd,u_test.retired[n].value,u_test.retired[n].next_pc);
   if(u_test.retired[n].mem_rmask!=0 || u_test.retired[n].mem_wmask!=0)
    $display("V2_MEM %0d %08h %h %h %08h %08h",order,u_test.retired[n].mem_addr,u_test.retired[n].mem_rmask,u_test.retired[n].mem_wmask,u_test.retired[n].mem_rdata,u_test.retired[n].mem_wdata);
   order++;
  end
 end
endmodule
