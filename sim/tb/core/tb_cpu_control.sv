`timescale 1ns/1ps
// Verification-only observation. Expected producer order comes from issued
// instruction ages, not the RTL resolver's slot ordering. No CPU state changes.
module tb_cpu_control;
  import cpu_types_pkg::*;
  tb_cpu #(.BtbEntries(32), .RasDepth(8)) u_test();
  `define D u_test.u_dut
  string scenario;
  integer wb_issue=0, raw=0, waw=0, reuse=0, partial=0, wb_raw=0, wb_waw=0, latest_unready=0;
  integer migrations=0, response_move=0, flush_response=0, m_complete=0, completion_stall=0;
  integer store_irq=0, store_quiesce=0, irq_entries=0, mret=0, csr_irq=0;
  integer cycles=0, fault_branch=0, m_cancel=0, m_overlap=0, csr_enable_pending=0, csr_clear_pending=0;
  logic [31:0] m_cancel_trap_cause=0;
  integer age[8]='{default:0}, issued=0;
  logic [31:0] identity_pc[8], gpr[32];
  logic [4:0] destination[8];
  logic [31:0] known=1;
  logic [7:0] live;
  logic [63:0] want_instret, want_cycle;
  logic [31:0] pc_after_trap, cause_after_trap, tval_after_trap;
  logic trap_edge, old_mie;
  integer count_retired;
  logic model_mie=0,model_mpie=0;
  logic [31:0] model_enables=0,model_epc=0,model_cause=0,model_tval=0;
  logic [31:0] expected_csr_source, expected_csr_updated, expected_csr_old;
  logic expected_csr_write;
  integer earliest;
  task automatic observe(input logic valid_bit, input logic [2:0] tag,
                         input logic [31:0] pc);
    if(valid_bit) begin
      if(live[tag] || age[tag]==0 || identity_pc[tag]!==pc)
        $fatal(1,"CONTROL stable identity duplicated or changed");
      live[tag]=1;
    end
  endtask
  function automatic logic writes_rd(input logic [31:0] insn);
    case(insn[6:0])
      7'h37,7'h17,7'h6f,7'h67,7'h03,7'h13,7'h33: return insn[11:7]!=0;
      7'h73:return insn[14:12]!=0 && insn[11:7]!=0;
      default:return 0;
    endcase
  endfunction
  initial begin
    if(!$value$plusargs("control_case=%s",scenario)) $fatal(1,"control case required");
  end
  // Deterministic response stalls align an old real load error with younger M.
  initial if($test$plusargs("control_m_cancel")) begin
    force u_test.allow_dr=1'b0;
    wait(!u_test.rst);
    for(int n=0;n<2;n++) begin
      integer trap_wait;
      integer response_wait;
      integer responses_before;
      integer traps_before;
      logic overlap_edge;
      do @(negedge u_test.clk);
      while(!(u_test.d_pending && u_test.d_expected_error && `D.m_busy &&
        (n==0 ? `D.u_m.state_q==2 : `D.m_rsp_valid)));
      responses_before=u_test.d_responses;
      traps_before=u_test.traps;
      overlap_edge=`D.m_rsp_valid;
      release u_test.allow_dr; u_test.allow_dr=1;
      // The testbench scoreboard uses blocking assignments in its posedge
      // monitor, and a cache may add response latency. Observe acceptance at
      // a later half-cycle using its monotonic count.
      response_wait=0;
      while(u_test.d_responses==responses_before && response_wait<12) begin
        @(negedge u_test.clk);
        response_wait++;
      end
      if(u_test.d_responses!=responses_before+1)
        $fatal(1,"CONTROL old load error response was not accepted");
      if(n==1 && !overlap_edge) $fatal(1,"CONTROL M complete/kill overlap absent");
      if(n==1) m_overlap++;
      // The LSU captures the accepted RAM response before its precise fault
      // reaches retirement. Count the trap in the posedge monitor because the
      // combinational trap output is only a one-cycle pulse.
      trap_wait=0;
      while(u_test.traps==traps_before && trap_wait<12) begin
        @(negedge u_test.clk);
        trap_wait++;
      end
      if(u_test.traps!=traps_before+1 || m_cancel_trap_cause!==32'd5)
        $fatal(1,"CONTROL old M cancellation fault missing after accepted load error");
      m_cancel++;
      // First case faults while M is still running and must register a kill.
      // In the second case completion overlaps the accepted old fault, so the
      // M result is already drained and no busy-unit kill should be required.
      if(n==0 && !`D.m_kill_q) $fatal(1,"CONTROL M cancel lost across trap edge");
      if(n==0) force u_test.allow_dr=1'b0;
    end
  end
  // A real old load fault versus a younger would-redirect EX branch. Holding
  // only the accepted RAM response leaves ISA state and all age checks intact.
  initial if($test$plusargs("control_fault_branch")) begin
    wait(!u_test.rst);
    wait(u_test.dv && u_test.da==32'h80003000);
    force u_test.allow_dr=1'b0;
    do @(negedge u_test.clk);
    while(!(u_test.d_pending && u_test.d_expected_error && `D.ex_q[0].valid &&
      `D.ex_q[0].dec.kind==KindBranch && `D.ex_complete[0].next_pc!=`D.ex_q[0].predicted_next));
    release u_test.allow_dr; u_test.allow_dr=1;
  end
  initial if($test$plusargs("control_csr_transition")) begin
    wait(!u_test.rst);
    do @(negedge u_test.clk);
    while(!(`D.wb_q[0].valid && `D.wb_q[0].insn==32'h30046073));
    u_test.irq_external=1;
    wait(u_test.trapped);
    do @(negedge u_test.clk);
    while(!(`D.wb_q[0].valid && `D.wb_q[0].insn==32'h30047073));
    u_test.irq_external=1;
  end
  always @(posedge u_test.clk) begin
    if(u_test.rst) begin
      known=1;
      model_mie=0;model_mpie=0;model_enables=0;
      model_epc=0;model_cause=0;model_tval=0;
      for(int n=0;n<8;n++) age[n]=0;
    end else begin
      cycles++;
      if(u_test.trapped) m_cancel_trap_cause=u_test.trap_cause;
      live=0;
      for(int n=0;n<2;n++) begin
        observe(`D.ex_q[n].valid,`D.ex_q[n].owner,`D.ex_q[n].pc);
        observe(`D.mem_q[n].valid,`D.mem_q[n].owner,`D.mem_q[n].pc);
        observe(`D.wb_q[n].valid,`D.wb_q[n].owner,`D.wb_q[n].pc);
      end
      if(`D.issue_fire) begin
        if(u_test.retired[0].valid || u_test.retired[1].valid) wb_issue++;
        for(int n=0;n<int'(`D.issue_count);n++) begin
          for(int s=0;s<2;s++) begin
            integer best,addr,port;
            logic used;
            logic [31:0] insn;
            insn=`D.fetch_insn[n]; port=2*n+s;
            addr=s==0 ? int'(insn[19:15]):int'(insn[24:20]);
            used=s==0 ? (insn[6:0] inside {7'h67,7'h63,7'h03,7'h23,7'h13,7'h33} ||
                         (insn[6:0]==7'h73 && insn[14:12]!=0 && !insn[14])) :
                         insn[6:0] inside {7'h63,7'h23,7'h33};
            best=-1;
            for(int t=0;t<8;t++) if(used && addr!=0 && live[t] && destination[t]==addr &&
              (best<0 || age[t]>age[best])) best=t;
            if(best>=0) begin
              logic [2:0] observed_owner;
              observed_owner=`D.source_owner[port];
              if($test$plusargs("control_bad_owner")) observed_owner=observed_owner^3'b001;
              if(!`D.source_bound[port] || observed_owner!==3'(best))
                $fatal(1,"CONTROL latest older producer selection");
              raw++;
              if(!`D.source_ready[port]) latest_unready++;
              if(u_test.retired[0].valid || u_test.retired[1].valid) wb_raw++;
            end else if(used && addr!=0 && known[addr] && `D.source_value[port]!==gpr[addr]) begin
              // WB write-through is accounted below, before comparison.
              logic same_edge_write;
              same_edge_write=0;
              for(int w=0;w<2;w++) if(u_test.retired[w].valid && u_test.retired[w].rd==addr &&
                `D.source_value[port]===u_test.retired[w].value) same_edge_write=1;
              if(!same_edge_write) $fatal(1,"CONTROL architectural source value");
            end
          end
          if(writes_rd(`D.fetch_insn[n])) for(int t=0;t<8;t++)
            if(live[t] && destination[t]==`D.fetch_insn[n][11:7]) begin
              waw++;
              if(u_test.retired[0].valid || u_test.retired[1].valid) wb_waw++;
            end
        end
        // Register all new identities only AFTER examining both old-source sets.
        for(int n=0;n<int'(`D.issue_count);n++) begin
          integer tag;
          tag=int'(`D.new_owner[n]);
          if(`D.allocated[tag] || live[tag]) $fatal(1,"CONTROL premature Tag recycle");
          if(age[tag]!=0) reuse++;
          issued++;age[tag]=issued;identity_pc[tag]=`D.fetch_pc[n];
          destination[tag]=writes_rd(`D.fetch_insn[n]) ? `D.fetch_insn[n][11:7]:5'b0;
        end
      end
      if(`D.mem_move || `D.ex_move) migrations++;
      if((`D.mem_move || `D.ex_move) && (u_test.dov&&u_test.dorr || `D.m_rsp_valid)) response_move++;
      if(`D.flush_fetch && u_test.ov && u_test.orr) flush_response++;
      if(`D.m_rsp_valid) m_complete++;
      if((`D.m_rsp_valid || u_test.dov&&u_test.dorr) &&
        ((`D.ex_q[0].valid && !`D.ex_move) || (`D.mem_q[0].valid && !`D.mem_move))) completion_stall++;
      if(u_test.d_pending && u_test.d_expected_write && u_test.irq_external) store_irq++;
      if(u_test.d_pending && u_test.d_expected_write && u_test.quiesce) store_quiesce++;
      if(u_test.retired[0].valid && !u_test.retired[1].valid && `D.wb_q[1].valid && `D.wb_q[1].fault) partial++;
      if(scenario=="partial" && u_test.trapped && u_test.trap_tval!==32'hffffffff)
        $fatal(1,"CONTROL L1 injected mtval literal");
      if(`D.mret_event) mret++;
      if(u_test.trapped && u_test.trap_cause[31]) irq_entries++;
      if(`D.csr_commit && u_test.irq_external) begin
        csr_irq++;
        if(u_test.retired[0].insn==32'h30046073) csr_enable_pending++;
        if(u_test.retired[0].insn==32'h30047073) csr_clear_pending++;
      end
      if(`D.wb_q[0].valid && `D.wb_complete[0].fault && `D.ex_q[0].valid &&
         `D.ex_q[0].dec.kind==KindBranch && `D.ex_complete[0].next_pc!=`D.ex_q[0].predicted_next) begin
        fault_branch++;
        if(!u_test.trapped || `D.branch_redirect || `D.issue_fire || u_test.dv&&u_test.dr)
          $fatal(1,"CONTROL old fault lost to young branch");
      end
      // Independent retirement order: Issue timestamps, not physical slot index.
      for(int n=0;n<2;n++) if(u_test.retired[n].valid) begin
        earliest=-1;
        for(int t=0;t<8;t++) if(live[t] && (earliest<0 || age[t]<age[earliest])) earliest=t;
        if(earliest<0 || identity_pc[earliest]!==u_test.retired[n].pc)
          $fatal(1,"CONTROL retirement bypassed older identity");
        live[earliest]=0;
      end
      // Machine 1.12 shadow for CSR interrupt eligibility and trap fields.
      // Source comes from the retirement-maintained RF or encoded zimm.
      if(u_test.retired[0].valid && u_test.retired[0].insn[6:0]==7'h73 &&
         u_test.retired[0].insn[14:12]!=0) begin
        expected_csr_source=u_test.retired[0].insn[14] ? {27'b0,u_test.retired[0].insn[19:15]} :
          (u_test.retired[0].insn[19:15]==0 ? 32'b0:gpr[u_test.retired[0].insn[19:15]]);
        expected_csr_write=u_test.retired[0].insn[13:12]==1 || u_test.retired[0].insn[19:15]!=0;
        case(u_test.retired[0].insn[31:20])
          12'h300:expected_csr_old=32'h1800 | (32'(model_mie)<<3) | (32'(model_mpie)<<7);
          12'h304:expected_csr_old=model_enables;
          12'h341:expected_csr_old=model_epc;
          12'h342:expected_csr_old=model_cause;
          12'h343:expected_csr_old=model_tval;
          default:expected_csr_old=0; // Other CSRs are not tracked by this shadow.
        endcase
        case(u_test.retired[0].insn[13:12])
          1:expected_csr_updated=expected_csr_source;
          2:expected_csr_updated=expected_csr_old | expected_csr_source;
          3:expected_csr_updated=expected_csr_old & ~expected_csr_source;
          default:expected_csr_updated=0;
        endcase
        if(expected_csr_write) case(u_test.retired[0].insn[31:20])
          12'h300:begin model_mie=expected_csr_updated[3];model_mpie=expected_csr_updated[7];end
          12'h304:model_enables=expected_csr_updated & 32'h888;
          12'h341:model_epc={expected_csr_updated[31:2],2'b0};
          12'h342:model_cause=expected_csr_updated;
          12'h343:model_tval=expected_csr_updated;
          default:begin end
        endcase
      end
      if(u_test.retired[0].valid && u_test.retired[0].insn==32'h30200073) begin
        model_mie=model_mpie;model_mpie=1;
      end
      if(u_test.trapped) begin
        model_mpie=model_mie;model_mie=0;
        model_epc=u_test.trap_pc;model_cause=u_test.trap_cause;model_tval=u_test.trap_tval;
      end
      count_retired=int'(u_test.retired[0].valid)+int'(u_test.retired[1].valid);
      want_instret=`D.u_csr.instret_q+(`D.u_csr.inhibit_q[2] ? 64'd0:64'(count_retired));
      want_cycle=`D.u_csr.cycle_q+(`D.u_csr.inhibit_q[0] ? 64'd0:64'd1);
      // Software counter-half writes intentionally override increments; dedicated
      // CSR TB tests their literal values. Do not mistake them for an increment.
      if(`D.csr_commit && `D.wb_q[0].dec.csr_addr inside {12'hb00,12'hb80}) want_cycle='x;
      if(`D.csr_commit && `D.wb_q[0].dec.csr_addr inside {12'hb02,12'hb82}) want_instret='x;
      for(int n=0;n<2;n++) if(u_test.retired[n].valid && u_test.retired[n].rd!=0) begin
        known[u_test.retired[n].rd]=1; gpr[u_test.retired[n].rd]=u_test.retired[n].value;
      end
      trap_edge=u_test.trapped; pc_after_trap=u_test.trap_pc;
      cause_after_trap=u_test.trap_cause;tval_after_trap=u_test.trap_tval;
      old_mie=`D.u_csr.mie_q;
      #1;
      if(!$isunknown(want_instret) && `D.u_csr.instret_q!==want_instret) $fatal(1,"CONTROL minstret prefix count");
      if(!$isunknown(want_cycle) && `D.u_csr.cycle_q!==want_cycle) $fatal(1,"CONTROL mcycle count");
      for(int n=1;n<32;n++) if(known[n] && `D.u_rf.registers_q[n]!==gpr[n]) $fatal(1,"CONTROL nonretired RF write");
      if(`D.u_csr.mie_q!==model_mie || `D.u_csr.mpie_q!==model_mpie ||
         `D.u_csr.enables_q!==model_enables || `D.u_csr.epc_q!==model_epc ||
         `D.u_csr.cause_q!==model_cause || `D.u_csr.tval_q!==model_tval)
        $fatal(1,"CONTROL independent CSR/IRQ state");
      if(trap_edge && (`D.u_csr.epc_q!==pc_after_trap || `D.u_csr.cause_q!==cause_after_trap ||
        `D.u_csr.tval_q!==tval_after_trap || `D.u_csr.mie_q!==0 || `D.u_csr.mpie_q!==old_mie))
        $fatal(1,"CONTROL trap CSR state");
    end
  end
  final begin
    $display("V2_CONTROL cycles=%0d wb_issue=%0d raw=%0d waw=%0d reuse=%0d partial=%0d migrations=%0d response_move=%0d flush_response=%0d m_complete=%0d store_irq=%0d store_quiesce=%0d irq=%0d mret=%0d csr_irq=%0d fault_branch=%0d m_cancel=%0d m_overlap=%0d completion_stall=%0d wb_raw=%0d wb_waw=%0d latest_unready=%0d csr_enable_pending=%0d csr_clear_pending=%0d",
      cycles,wb_issue,raw,waw,reuse,partial,migrations,response_move,flush_response,m_complete,
      store_irq,store_quiesce,irq_entries,mret,csr_irq,fault_branch,m_cancel,m_overlap,completion_stall,wb_raw,wb_waw,latest_unready,csr_enable_pending,csr_clear_pending);
    if(scenario=="owner" && (wb_issue==0 || raw==0 || waw==0 || reuse==0 || response_move==0 || flush_response==0 || completion_stall==0 || wb_raw==0 || wb_waw==0 || latest_unready==0)) $fatal(1,"CONTROL owner coverage missing");
    if(scenario=="partial" && partial==0) $fatal(1,"CONTROL partial coverage missing");
    if(scenario=="m_cancel" && (m_cancel!=2 || m_overlap!=1)) $fatal(1,"CONTROL M overlap coverage missing");
    if(scenario=="store_irq" && (store_irq==0 || irq_entries==0 || mret==0)) $fatal(1,"CONTROL store IRQ coverage missing");
    if(scenario=="store_reset" && store_quiesce==0) $fatal(1,"CONTROL store quiesce coverage missing");
    if(scenario=="csr" && (csr_enable_pending!=2 || csr_clear_pending!=1 || mret!=2 || irq_entries!=2)) $fatal(1,"CONTROL CSR IRQ coverage missing");
    if(scenario=="fault_branch" && fault_branch==0) $fatal(1,"CONTROL fault branch coverage missing");
  end
  `undef D
endmodule
