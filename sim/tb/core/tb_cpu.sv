`timescale 1ns/1ps
module tb_cpu;
  parameter integer RasDepth=0,BtbEntries=16;
  parameter bit EarlyMemory=1;
  parameter bit DeferredOperands=1;
  parameter bit RegisteredBranchKill=1;
  parameter bit BranchAluPair=1;
  parameter bit SingleIssue=0;
parameter bit AtomicA=0;
parameter bit PrivU=0;
parameter bit PrivS=0;
// Linux MMU: Sv32 core and a larger test RAM (page tables and test pages live above the 8 KiB image).
parameter bit MmuSv32=0;
parameter integer RamBytes=8192;
localparam logic [31:0] RamEnd=32'h80000000+RamBytes;
  import cpu_types_pkg::*;
  logic clk=0;
  always #5 clk=~clk;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  logic rst=1,quiesce=0;
  wire quiet,iv,ir,iid,ov,orr,oid,dv,dr,dw,dov,dorr,de,sync,ack;
  wire [31:0] ia,da,wd,rd,trap_pc,trap_cause,trap_tval;
  wire [63:0] idata;
  wire [1:0] ie,size;
  wire [3:0] mask;
  wire [2:0] owner,ro;
  wire ram_ir,ram_ov,ram_dr,ram_dov;
  logic stalls=0,irq_test=0,irq_external=0;
  logic irq_matrix=0,irq_fault=0,irq_software=0,irq_timer=0;
  logic expect_counters=0;
  integer irq_amo_at=0,amo_count=0;
  logic amo_seen_q=0,irq_amo_fired=0;
  integer counter_bins[3]='{default:0};
  logic allow_i=1,allow_d=1,allow_ir=1,allow_dr=1;
  integer seed=1;
  logic [31:0] random_q=1,last_boundary=32'h80000000;
  wire trapped;
  wire retirement_t retired[2];
  logic [63:0] clocks=0;
  integer checks=0,dual=0,traps=0,fences=0,signature=0,finish_delay=0;
  integer expected_traps=1;
  // +tohost=<hex>: the program's tohost word (upstream env/v places it in its .tohost section)
  logic [31:0] tohost_addr=32'h80001ff0;
  logic d_pending=0,i_pending=0,d_expected_error=0,d_expected_write=0;
  logic i_expected_id=0;
  logic [2:0] d_expected_owner=0;
  logic [31:0] shadow[RamBytes/4],init_low[RamBytes/8],init_high[RamBytes/8],d_expected=0;
  logic [63:0] i_expected=0;
  logic [1:0] i_expected_error=0;
  integer d_accepts=0,d_responses=0,i_accepts=0,i_responses=0;
  logic reset_test=0,reset_armed=0,reset_finished=0;
  integer reset_phase=0,reset_delay=0;
  logic [63:0] expected_order=0;
  logic partial_test=0;
  logic expect_ex_memory=0;
  integer ex_memory_accepts=0;
  logic expect_deferred=0;
  integer deferred_issues=0;
  logic expect_registered_redirect=0;
  integer redirect_issues=0;
  integer redirect_kills=0;
  logic expect_branch_pairs=0;
  integer branch_pairs=0,branch_pairs_taken=0,branch_pairs_fault=0;
  logic redirect_pending=0;
  integer partial_phase=0,partial_old_retire=0;
  logic [31:0] partial_pc=0,partial_old_pc=0;
  assign ir=ram_ir && allow_i;
  assign ov=ram_ov && allow_ir;
  assign dr=ram_dr && allow_d;
  assign dov=ram_dov && allow_dr;
  cpu #(.BootPc(32'h80000000),.TrapEntry(32'h80000100),.RasDepth(RasDepth),.BtbEntries(BtbEntries),.EarlyMemory(EarlyMemory),.DeferredOperands(DeferredOperands),.RegisteredBranchKill(RegisteredBranchKill),.BranchAluPair(BranchAluPair),.DualIssue(!SingleIssue),.AtomicA(AtomicA),.PrivU(PrivU),.PrivS(PrivS),.MmuSv32(MmuSv32),.PtwBase(32'h80000000),.PtwLimit(RamEnd)) u_dut(.clk_i(clk),.rst_i(rst),.quiesce_i(quiesce),.quiescent_o(quiet),
    .i_req_valid_o(iv),.i_req_ready_i(ir),.i_req_addr_o(ia),.i_req_id_o(iid),
    .i_rsp_valid_i(ov),.i_rsp_ready_o(orr),.i_rsp_data_i(idata),.i_rsp_error_i(ie),.i_rsp_id_i(oid),
    .d_req_valid_o(dv),.d_req_ready_i(dr),.d_req_addr_o(da),.d_req_data_o(wd),
    .d_req_write_o(dw),.d_req_mask_o(mask),.d_req_size_o(size),.d_req_owner_o(owner),
    .d_rsp_valid_i(dov),.d_rsp_ready_o(dorr),.d_rsp_data_i(rd),.d_rsp_error_i(de),.d_rsp_owner_i(ro),
    .sync_o(sync),.sync_i(ack),.d_drained_i(1'b1),.time_i(clocks),.irq_software_i(irq_software),.irq_timer_i(irq_timer),.irq_external_i(irq_external),
    .retire_o(retired),.trap_o(trapped),.trap_pc_o(trap_pc),.trap_cause_o(trap_cause),.trap_tval_o(trap_tval));
  pango_exec_ram #(.Bytes(RamBytes),.Base(32'h80000000),.InitLow("ram-low.hex"),.InitHigh("ram-high.hex")) u_ram(
    .clk_i(clk),.rst_i(rst),.i_valid_i(iv && allow_i),.i_ready_o(ram_ir),.i_addr_i(ia),.i_id_i(iid),
    .i_valid_o(ram_ov),.i_ready_i(orr && allow_ir),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
    .d_valid_i(dv && allow_d),.d_ready_o(ram_dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),.d_mask_i(mask),
    .d_owner_i(owner),.d_valid_o(ram_dov),.d_ready_i(dorr && allow_dr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
    .sync_i(sync),.sync_o(ack));
  always @(posedge clk) if(!rst) begin
    clocks<=clocks+1;
    if(SingleIssue && ((u_dut.issue_fire && u_dut.issue_count>1) ||
       u_dut.ex_q[1].valid || u_dut.mem_q[1].valid || u_dut.wb_q[1].valid || retired[1].valid))
      $fatal(1,"single-issue mode allowed Lane1 instruction");
    if(u_dut.ex_move && u_dut.ex_q[0].dec.kind==KindBranch && u_dut.ex_q[1].valid) begin
      branch_pairs++;
      if(u_dut.ex_complete[0].fault) branch_pairs_fault++;
      else if(u_dut.ex_complete[0].next_pc!=u_dut.ex_q[0].pc+4) branch_pairs_taken++;
      if((u_dut.ex_complete[0].fault || u_dut.ex_complete[0].next_pc!=u_dut.ex_q[0].pc+4) &&
         u_dut.mem_d[1].valid) $fatal(1,"taken/fault branch retained same-group young ALU");
    end
    if(expect_registered_redirect && redirect_pending) begin
      if(u_dut.ex_q[0].valid) redirect_kills++;
      if(u_dut.ex_move || u_dut.issue_fire || u_dut.m_valid ||
         (dv && dr && u_dut.ex_q[0].valid && owner==u_dut.ex_q[0].owner))
        $fatal(1,"young work escaped preceding redirect");
    end
    redirect_pending=u_dut.branch_redirect;
    if(u_dut.branch_redirect && u_dut.issue_fire) redirect_issues++;
    if(u_dut.issue_fire) for(int n=0;n<int'(u_dut.issue_count);n++)
      if(!u_dut.source_ready[2*n] || !u_dut.source_ready[2*n+1]) deferred_issues++;
    if(!u_dut.u_csr.inhibit_q[2]) counter_bins[int'(retired[0].valid)+int'(retired[1].valid)]++;
    if(expect_ex_memory && u_dut.ex_q[0].valid &&
       (u_dut.ex_q[0].dec.kind==KindLoad || u_dut.ex_q[0].dec.kind==KindStore))
      $display("V2_EX_D_DEBUG pc=%h mem=%b%b wb=%b%b age=%b lv=%b lr=%b bus=%b%b tag=%d ex=%d",
        u_dut.ex_q[0].pc,u_dut.mem_q[1].valid,u_dut.mem_q[0].valid,
        u_dut.wb_q[1].valid,u_dut.wb_q[0].valid,u_dut.d_age_clear,
        u_dut.l_valid,u_dut.l_ready,dv,dr,owner,u_dut.ex_q[0].owner);
    // Independent accepted-transaction scoreboard around the REAL Vendor RAM.
    // Compare old response before reusing N1 identity on the same edge.
    if(ov&&orr) begin
      if(!i_pending||oid!==i_expected_id||ie!==i_expected_error||
         (ie==0&&idata!==i_expected)) $fatal(1,"I transaction identity/data/error");
      i_pending=0;i_responses++;
    end
    if(dov&&dorr) begin
      if(!d_pending||ro!==d_expected_owner||de!==d_expected_error||
         (!de&&!d_expected_write&&rd!==d_expected)) $fatal(1,"D transaction identity/data/error");
      d_pending=0;d_responses++;
    end
    if(iv&&ir) begin
      if(i_pending) $fatal(1,"I capacity exceeded");
      i_pending=1;i_expected_id=iid;i_accepts++;
      i_expected_error=(ia<32'h80000000||ia>=RamEnd) ? 3:0;
      if(i_expected_error==0) i_expected={shadow[(ia-32'h80000000)/4+1],shadow[(ia-32'h80000000)/4]};
    end
    if(dv&&dr) begin
      // A page-table read (MmuSv32) is not an instruction's access.
      if(u_dut.ex_q[0].valid && owner==u_dut.ex_q[0].owner && !u_dut.mmu_walk_req) begin
        if(u_dut.mem_q[0].valid || u_dut.mem_q[1].valid) $fatal(1,"EX D passed older MEM");
        for(int n=0;n<2;n++) if(u_dut.wb_q[n].valid && !retired[n].valid)
          $fatal(1,"EX D passed nonretired older WB");
        ex_memory_accepts++;
      end
      if(d_pending) $fatal(1,"D repeated acceptance before response");
      d_pending=1;d_expected_owner=owner;d_expected_write=dw;d_accepts++;
      d_expected_error=da<32'h80000000||da>=RamEnd;
      if(!d_expected_error) begin
        d_expected=shadow[(da-32'h80000000)/4];
        if(dw) for(int b=0;b<4;b++) if(mask[b]) shadow[(da-32'h80000000)/4][b*8+:8]=wd[b*8+:8];
      end
      if(reset_test && !reset_finished) reset_armed=1;
    end
    if(retired[0].valid&&retired[1].valid) dual++;
    for(int n=0;n<2;n++) if(retired[n].valid) begin
      if(retired[n].order!==expected_order) $fatal(1,"retirement order/duplicate");
      expected_order++;
      $display("V2_RETIRE %0d %08h %08h %0d %08h %08h",retired[n].order,retired[n].pc,retired[n].insn,retired[n].rd,retired[n].value,retired[n].next_pc);
      if(retired[n].mem_rmask!=0 || retired[n].mem_wmask!=0)
        $display("V2_MEM %0d %08h %h %h %08h %08h",retired[n].order,retired[n].mem_addr,
          retired[n].mem_rmask,retired[n].mem_wmask,retired[n].mem_rdata,retired[n].mem_wdata);
      last_boundary=retired[n].next_pc;
      checks++;
    end
    if(trapped) begin
      $display("V2_TRAP %08h %08h %08h",trap_pc,trap_cause,trap_tval);traps++;
      if(trap_cause[31]) begin
        if(trap_pc!==last_boundary || trap_tval!==0) $fatal(1,"IRQ precise boundary");
        if(irq_matrix) case(trap_cause[4:0])
          11:irq_external=0;
          3:irq_software=0;
          7:irq_timer=0;
          default:$fatal(1,"unexpected IRQ cause");
        endcase
        else irq_external=0;
      end
    end
    if(partial_test && partial_phase>=1) begin
      if(retired[0].valid&&retired[0].pc==partial_old_pc) partial_old_retire++;
      if(partial_phase==1) begin
        if(!retired[0].valid||retired[1].valid||trapped) $fatal(1,"L1 fault must first retire only L0");
        partial_phase=2;
      end else if(partial_phase==2) begin
        if(retired[0].valid||retired[1].valid||!trapped||trap_pc!==partial_pc||trap_cause!=2||partial_old_retire!=1)
          $fatal(1,"partial retirement/trap identity");
        $display("V2_PARTIAL L0_once=1 L1_never=1 trap_next_edge=1");
        $display("V2_PASS checks=%0d",checks);$finish;
      end
    end
    if(sync&&ack) fences++;
    if(irq_test && dv&&dr&&dw&&da==32'h80001fe0) irq_external=1;
    // +amo_irq_at=N: raise MEI in the cycle the N-th A instruction first occupies WB, so the
    // interrupt arrives while that AMO/LR/SC executes (it must wait for its retirement).
    if(AtomicA && u_dut.amo_active && !amo_seen_q) begin
      amo_count++;
      if(amo_count==irq_amo_at) begin irq_external=1;irq_amo_fired=1; end
    end
    amo_seen_q=AtomicA && u_dut.amo_active;
    if(irq_fault && dv&&dr&&dw&&da==32'h80003000) irq_external=1;
    if(irq_matrix && dv&&dr&&dw&&da==32'h80001fe0) begin
      if(wd!=1 || irq_external || irq_software || irq_timer) $fatal(1,"IRQ matrix repeated trigger");
      irq_external=1;irq_software=1;irq_timer=1;
    end
    if(dv&&dr&&dw&&da==tohost_addr) begin
      if(signature!=0||wd!=1||mask!=15) $fatal(1,"failed/duplicate program signature %h",wd);
      signature=1;
    end
    if(signature!=0) begin
      finish_delay++;
      // End 8 cycles after the signature, or later once an access still in flight has completed
      // (env/v writes tohost's upper word right after it).
      if(finish_delay>=8 && !d_pending) begin
        if(expect_ex_memory && ex_memory_accepts==0) $fatal(1,"missing safe EX memory acceptance");
        if(expect_deferred && deferred_issues==0) $fatal(1,"missing deferred operand issue");
        if(expect_registered_redirect && redirect_issues==0) $fatal(1,"missing registered redirect speculative issue");
        if(expect_registered_redirect && redirect_kills==0) $fatal(1,"missing registered redirect cancelled slot");
        if(expect_branch_pairs && (branch_pairs==0 || branch_pairs_taken==0 || branch_pairs_fault==0))
          $fatal(1,"missing conditional branch pair/taken/fault observations");
        if(expect_branch_pairs) $display("V2_BRANCH_PAIRS groups=%0d taken=%0d fault=%0d",branch_pairs,branch_pairs_taken,branch_pairs_fault);
        if(expect_counters) begin
          if(SingleIssue) begin
            if(counter_bins[0]==0 || counter_bins[1]==0 || counter_bins[2]!=0)
              $fatal(1,"invalid single-issue retirement bins %0d/%0d/%0d",counter_bins[0],counter_bins[1],counter_bins[2]);
          end else begin
            for(int n=0;n<3;n++) if(counter_bins[n]==0) $fatal(1,"missing counter retirement bin %d",n);
          end
          $display("V2_COUNTER retire0=%0d retire1=%0d retire2=%0d",counter_bins[0],counter_bins[1],counter_bins[2]);
        end
        if(reset_test && !reset_finished) $fatal(1,"warm reset was not exercised");
        if(irq_amo_at!=0 && !irq_amo_fired) $fatal(1,"irq_amo target A instruction never reached WB");
        if(irq_amo_at!=0) $display("V2_IRQ_AMO target=%0d a_instructions=%0d",irq_amo_at,amo_count);
        // +traps=-1: the trap count is not checked (upstream privileged tests trap a test-dependent number of times;
        // they check themselves and every trap is compared against Spike).
        if((SingleIssue ? dual!=0:dual==0)||(expected_traps>=0 && traps!=expected_traps)||fences==0||checks<30) $fatal(1,"missing CPU observations dual=%d traps=%d fence=%d",dual,traps,fences);
        if(d_pending || d_accepts!=d_responses) $fatal(1,"D transaction not completed at test end");
        $display("V2_CPU dual=%0d traps=%0d fence=%0d D=%0d I=%0d EX_D=%0d",dual,traps,fences,d_accepts,i_accepts,ex_memory_accepts);
        $display("V2_DEFERRED issues=%0d",deferred_issues);
        $display("V2_REGISTERED_REDIRECT issues=%0d kills=%0d",redirect_issues,redirect_kills);
        $display("V2_PASS checks=%0d",checks);$finish;
      end
    end
  end
  initial begin
    $readmemh("ram-low.hex",init_low);$readmemh("ram-high.hex",init_high);
    for(int n=0;n<RamBytes/8;n++) begin shadow[2*n]=init_low[n];shadow[2*n+1]=init_high[n];end
    stalls=$test$plusargs("stalls");irq_matrix=$test$plusargs("irq_matrix");
    irq_fault=$test$plusargs("irq_fault");
    // test$plusargs is a prefix match: +irq_matrix also matches "irq".
    irq_test=$test$plusargs("irq") && !irq_matrix && !irq_fault;
    expect_counters=$test$plusargs("csr_counters");
    reset_test=$test$plusargs("warm_reset");
    partial_test=$test$plusargs("partial");
    expect_ex_memory=$test$plusargs("ex_memory");
    expect_deferred=$test$plusargs("deferred_operands");
    expect_registered_redirect=$test$plusargs("registered_redirect");
    expect_branch_pairs=$test$plusargs("branch_pairs");
    if($value$plusargs("seed=%d",seed)) begin end
    random_q=32'(seed);
    if($value$plusargs("traps=%d",expected_traps)) begin end
    if($value$plusargs("tohost=%h",tohost_addr)) begin end
    // Not named irq_*: $test$plusargs("irq") is a prefix match and would also arm irq_test.
    if($value$plusargs("amo_irq_at=%d",irq_amo_at)) begin end
    repeat(3) @(negedge clk);rst=0;
  end
  always @(negedge clk) begin
    if(partial_test && partial_phase==0 && u_dut.wb_q[0].valid && u_dut.wb_q[1].valid) begin
      partial_pc=u_dut.wb_q[1].pc;partial_old_pc=u_dut.wb_q[0].pc;
      // Fault injection checks the retirement arbiter's otherwise hard-to-hit
      // second-slot poison path; it does not fabricate an architectural ISA test.
      force u_dut.wb_q[1].fault=1'b1;
      force u_dut.wb_q[1].cause=5'd2;
      force u_dut.wb_q[1].tval=32'hffffffff;
      partial_phase=1;
    end
    if(!rst && stalls) begin
      random_q={random_q[30:0],random_q[31]^random_q[21]^random_q[1]^random_q[0]};
      allow_i=random_q[3]||random_q[12];allow_ir=random_q[5]||random_q[11];
      allow_d=random_q[7]||random_q[10];allow_dr=random_q[4]||random_q[19];
    end
    if(reset_test && !reset_finished) case(reset_phase)
      0:if(reset_armed) begin
        // Hold the already-accepted response before the next sampling edge.
        // Waiting another negedge allows an L=1 response to drain first.
        quiesce=1;allow_dr=0;reset_delay=8;reset_phase=1;
      end
      1:begin
        if(reset_delay>0) begin
          allow_dr=0;reset_delay--;
          if(quiet) $fatal(1,"quiescent before accepted D drained");
        end else begin
          allow_dr=1;
          if(quiet) begin
            if(d_pending||i_pending) $fatal(1,"quiescent leaked transaction");
            rst=1;reset_phase=2;reset_delay=2;
          end
        end
      end
      2:begin
        reset_delay--;
        if(reset_delay==0) begin rst=0;quiesce=0;reset_finished=1;expected_order=0;last_boundary=32'h80000000;end
      end
      default:begin end
    endcase
  end
  `include "directed_profile.svh"
  // +timeout_ns=N extends the watchdog for long directed loops (official lrsc); default unchanged.
  initial begin
    longint unsigned timeout_ns=100000;
    if($value$plusargs("timeout_ns=%d",timeout_ns)) begin end
    #(timeout_ns);$fatal(1,"CPU timeout");
  end
endmodule
module tb_cpu_conservative_memory;tb_cpu #(.EarlyMemory(0)) u_test();endmodule
module tb_cpu_no_deferred;tb_cpu #(.DeferredOperands(0)) u_test();endmodule
module tb_cpu_captured_branch;tb_cpu #(.RegisteredBranchKill(0)) u_test();endmodule
module tb_cpu_ras4;tb_cpu #(.RasDepth(4)) u_test();endmodule
module tb_cpu_ras8;tb_cpu #(.RasDepth(8)) u_test();endmodule
module tb_cpu_btb32_ras8;tb_cpu #(.BtbEntries(32),.RasDepth(8)) u_test();endmodule
module tb_cpu_no_branch_pair;tb_cpu #(.BranchAluPair(0)) u_test();endmodule
module tb_cpu_single_issue;tb_cpu #(.SingleIssue(1)) u_test();endmodule
module tb_cpu_btb32_ras8_single_issue;tb_cpu #(.BtbEntries(32),.RasDepth(8),.SingleIssue(1)) u_test();endmodule
module tb_cpu_atomic;tb_cpu #(.AtomicA(1)) u_test();endmodule
module tb_cpu_btb32_ras8_atomic;tb_cpu #(.BtbEntries(32),.RasDepth(8),.AtomicA(1)) u_test();endmodule
module tb_cpu_atomic_privu;tb_cpu #(.AtomicA(1),.PrivU(1)) u_test();endmodule
module tb_cpu_btb32_ras8_atomic_privu;tb_cpu #(.BtbEntries(32),.RasDepth(8),.AtomicA(1),.PrivU(1)) u_test();endmodule
module tb_cpu_atomic_privu_privs;tb_cpu #(.AtomicA(1),.PrivU(1),.PrivS(1)) u_test();endmodule
module tb_cpu_atomic_privu_privs_mmu;tb_cpu #(.AtomicA(1),.PrivU(1),.PrivS(1),.MmuSv32(1),.RamBytes(65536)) u_test();endmodule
module tb_cpu_atomic_privu_privs_mmu_vm;tb_cpu #(.AtomicA(1),.PrivU(1),.PrivS(1),.MmuSv32(1),.RamBytes(1048576)) u_test();endmodule
module tb_cpu_btb32_ras8_atomic_privu_privs_mmu_vm;tb_cpu #(.BtbEntries(32),.RasDepth(8),.AtomicA(1),.PrivU(1),.PrivS(1),.MmuSv32(1),.RamBytes(1048576)) u_test();endmodule
module tb_cpu_btb32_ras8_atomic_privu_privs_mmu;tb_cpu #(.BtbEntries(32),.RasDepth(8),.AtomicA(1),.PrivU(1),.PrivS(1),.MmuSv32(1),.RamBytes(65536)) u_test();endmodule
module tb_cpu_btb32_ras8_atomic_privu_privs;tb_cpu #(.BtbEntries(32),.RasDepth(8),.AtomicA(1),.PrivU(1),.PrivS(1)) u_test();endmodule

module tb_cpu_btb32;tb_cpu #(.BtbEntries(32)) u_test();endmodule
module tb_cpu_btb32_ras4;tb_cpu #(.BtbEntries(32),.RasDepth(4)) u_test();endmodule
