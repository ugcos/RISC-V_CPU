`timescale 1ns/1ps
module tb_coremark;
  parameter bit PredictionEnable=1;
  parameter bit FastMultiply=1;
  parameter bit BranchAluPair=1;
  parameter bit SingleIssue=0;
  parameter integer RasDepth=0,BtbEntries=16;
  import cpu_types_pkg::*;
  logic clk=0;
  always #5 clk=~clk;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  logic rst=1;
  wire iv,ir,iid,ov,orr,oid,dv,dr,dw,dov,dorr,de,sync,ack,quiet,trapped;
  wire [31:0] ia,da,wd,rd,trap_pc,trap_cause,trap_tval;
  wire [63:0] idata;
  wire [1:0] ie,size;
  wire [3:0] mask;
  wire [2:0] owner,ro;
  wire retirement_t retired[2];
  logic [63:0] clocks=0,commits=0,dual=0;
  logic timed=0,timing_finished=0;
  logic [63:0] timed_cycles=0,timed_retired=0,timed_dual=0;
  logic [63:0] timed_branch=0,timed_taken=0,timed_redirect=0,timed_no_fetch=0;
  logic [63:0] timed_m=0,timed_d=0,timed_dependency=0;
  integer console,signature_delay=0;
  longint unsigned cycle_limit=10000000;
  cpu #(.BootPc(32'h80000000),.TrapEntry(32'h80000100),.PredictionEnable(PredictionEnable),
    .RasDepth(RasDepth),.BtbEntries(BtbEntries),.FastMultiply(FastMultiply),.BranchAluPair(BranchAluPair),.DualIssue(!SingleIssue)) u_cpu(
    .clk_i(clk),.rst_i(rst),.quiesce_i(1'b0),.quiescent_o(quiet),
    .i_req_valid_o(iv),.i_req_ready_i(ir),.i_req_addr_o(ia),.i_req_id_o(iid),
    .i_rsp_valid_i(ov),.i_rsp_ready_o(orr),.i_rsp_data_i(idata),.i_rsp_error_i(ie),.i_rsp_id_i(oid),
    .d_req_valid_o(dv),.d_req_ready_i(dr),.d_req_addr_o(da),.d_req_data_o(wd),
    .d_req_write_o(dw),.d_req_mask_o(mask),.d_req_size_o(size),.d_req_owner_o(owner),
    .d_rsp_valid_i(dov),.d_rsp_ready_o(dorr),.d_rsp_data_i(rd),.d_rsp_error_i(de),.d_rsp_owner_i(ro),
    .sync_o(sync),.sync_i(ack),.time_i(clocks),.irq_software_i(1'b0),.irq_timer_i(1'b0),.irq_external_i(1'b0),
    .retire_o(retired),.trap_o(trapped),.trap_pc_o(trap_pc),.trap_cause_o(trap_cause),.trap_tval_o(trap_tval));
  pango_exec_ram #(.Bytes(32768),.Base(32'h80000000),.InitLow("ram-low.hex"),.InitHigh("ram-high.hex")) u_ram(
    .clk_i(clk),.rst_i(rst),.i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
    .i_valid_o(ov),.i_ready_i(orr),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
    .d_valid_i(dv),.d_ready_o(dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),.d_mask_i(mask),
    .d_owner_i(owner),.d_valid_o(dov),.d_ready_i(dorr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
    .sync_i(sync),.sync_o(ack));
  `include "coremark_profile.svh"
  initial begin
    if($value$plusargs("max_cycles=%d",cycle_limit) && cycle_limit==0)
      $fatal(1,"CoreMark max_cycles must be positive");
    console=$fopen("console.log","w");repeat(3) @(negedge clk);rst=0;
  end
  always @(posedge clk) if(!rst) begin
    clocks<=clocks+1;
    if(SingleIssue && (retired[1].valid || u_cpu.ex_q[1].valid || u_cpu.mem_q[1].valid || u_cpu.wb_q[1].valid))
      $fatal(1,"single-issue CoreMark configuration allowed Lane1 instruction");
    for(int n=0;n<2;n++) if(retired[n].valid) commits<=commits+64'(int'(retired[0].valid)+int'(retired[1].valid));
    if(retired[0].valid && retired[1].valid) dual<=dual+1;
    for(int n=0;n<2;n++) if(retired[n].valid && retired[n].insn[31:20]==12'hb00 &&
      retired[n].insn[6:0]==7'h73) begin
      if(!timing_finished) begin
        if(timed) begin timed=0;timing_finished=1;end
        else timed=1;
      end
    end
    if(timed) begin
      sample_profile(); // Same observer process/window: no cross-always sampling race.
      timed_cycles++;
      timed_retired+=64'(int'(retired[0].valid)+int'(retired[1].valid));
      if(retired[0].valid&&retired[1].valid) timed_dual++;
      if(u_cpu.branch_redirect) timed_redirect++;
      if(u_cpu.fetch_valid==0) timed_no_fetch++;
      if(u_cpu.m_busy) timed_m++;
      if(u_cpu.l_busy) timed_d++;
      if(u_cpu.fetch_valid[0] && !(u_cpu.source_ready[0]&&u_cpu.source_ready[1])) timed_dependency++;
      for(int n=0;n<2;n++) if(retired[n].valid && retired[n].insn[6:0]==7'h63) begin
        timed_branch++;
        if(retired[n].next_pc!=retired[n].pc+4) timed_taken++;
      end
    end
    if(trapped) $fatal(1,"CoreMark unexpected trap pc=%h cause=%h tval=%h",trap_pc,trap_cause,trap_tval);
    if(dv&&dr&&dw&&da==32'h80007fe0) $fwrite(console,"%c",wd[7:0]);
    if(dv&&dr&&dw&&da==32'h80007ff0) begin
      if(wd!=1||signature_delay!=0) $fatal(1,"CoreMark fail/duplicate signature");
      signature_delay=1;
    end
    if(signature_delay!=0) begin
      signature_delay++;
      if(signature_delay==12) begin
        $fclose(console);$display("V2_CALIBRATION cycles=%0d retired=%0d dual=%0d",clocks,commits,dual);
        $display("V2_PROFILE cycles=%0d retired=%0d dual=%0d branch=%0d taken=%0d redirects=%0d no_fetch=%0d M_busy=%0d D_busy=%0d dependency=%0d",timed_cycles,timed_retired,timed_dual,timed_branch,timed_taken,timed_redirect,timed_no_fetch,timed_m,timed_d,timed_dependency);
        $display("V2_PASS checks=%0d",commits);$finish;
      end
    end
    if(clocks!=0 && clocks%100000==0) $display("V2_PROGRESS cycles=%0d retired=%0d",clocks,commits);
    if(clocks>cycle_limit) $fatal(1,"CoreMark cycle timeout limit=%0d",cycle_limit);
  end
endmodule
module tb_coremark_btb32_ras8_no_branch_pair;
  tb_coremark #(.BtbEntries(32),.RasDepth(8),.BranchAluPair(0)) u_test();
endmodule

module tb_coremark_no_prediction;
  tb_coremark #(.PredictionEnable(0)) u_test();
endmodule
module tb_coremark_ras4;tb_coremark #(.RasDepth(4)) u_test();endmodule
module tb_coremark_ras8;tb_coremark #(.RasDepth(8)) u_test();endmodule
module tb_coremark_btb32;tb_coremark #(.BtbEntries(32)) u_test();endmodule
module tb_coremark_btb32_ras8;tb_coremark #(.BtbEntries(32),.RasDepth(8)) u_test();endmodule
module tb_coremark_btb32_ras8_slowmul;
  tb_coremark #(.BtbEntries(32),.RasDepth(8),.FastMultiply(0)) u_test();
endmodule
module tb_coremark_btb32_ras8_single_issue;
  tb_coremark #(.BtbEntries(32),.RasDepth(8),.SingleIssue(1)) u_test();
endmodule

module tb_coremark_btb32_ras4;tb_coremark #(.BtbEntries(32),.RasDepth(4)) u_test();endmodule
module tb_coremark_btb32_ras8_no_deferred;
 tb_coremark #(.BtbEntries(32),.RasDepth(8)) u_test();
 defparam u_test.u_cpu.DeferredOperands=0;
endmodule
module tb_coremark_btb32_ras8_conservative_memory;
 tb_coremark #(.BtbEntries(32),.RasDepth(8)) u_test();
 defparam u_test.u_cpu.EarlyMemory=0;
endmodule
