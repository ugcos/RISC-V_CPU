`timescale 1ns/1ps
// Verification only. No force, no CPU input or physical RTL modifications.
module tb_issue_analysis;
 parameter bit Single=0;
 import cpu_types_pkg::*;
 tb_coremark #(.BtbEntries(32),.RasDepth(8),.SingleIssue(Single)) u_test();
 `define D u_test.u_cpu
 logic active=0,finished=0;
 longint unsigned cyc=0,window_cyc=0,issues[3]='{default:0},retires[3]='{default:0};
 longint unsigned primary[12]='{default:0},primary_by_issue[36]='{default:0},raw[10]='{default:0},reason_masks[1024]='{default:0};
 longint unsigned overlap[8]='{default:0},occupancy[64]='{default:0},overlap_occupancy[512]='{default:0};
 longint unsigned turnover_opportunity=0,turnover_zero=0;integer last_accept=0;longint unsigned accept_gap_hist[16]='{default:0};
 longint unsigned exhold_detail[8]='{default:0},supply_eligible_blocked=0,supply_ineligible=0;
 longint unsigned accepted=0,retired=0,cancelled=0,live_at_start=0,live_at_end=0;
 longint unsigned group_total[6]='{default:0},group_window[6]='{default:0};
 longint unsigned pair_issued=0,scalar_issued=0,tag_seq=0,group_seq=0,all_retire=0;
 longint unsigned actual_accepted[2]='{default:0},actual_retired[2]='{default:0},cancel_lane[2]='{default:0};
 logic alive[8]='{default:0};
 longint unsigned born[8],gid[8],born_cycle[8],d_accept[8],d_response[8],d_complete[8];
 integer lane[8];logic [31:0] saved_pc[8],saved_insn[8];
 integer group_size[16]='{default:0},group_ret[16],group_cancel[16];
 longint unsigned group_first[16],group_last[16],group_label[16];
 logic group_inside[16];
 logic [7:0] post_live,retired_edge;
 logic [1:0] take;logic [2:0] tags[2];logic [31:0] pcs[2],insns[2];
 logic [7:0] pre_core_killed,pre_branch_killed,pre_group_killed;
 longint unsigned cancellation_reason[4]='{default:0},cancel_dual=0,cancel_single=0;
 logic win,flush_reason,serial_reason,pressure_reason,owner_reason,if_reason,type_reason,hazard_reason,l1wait;
 logic pair_semantic,pair_raw,pair_waw,branch_barrier;
 integer nret,nissue,bucket,mask,ov,occ,k,all_live;integer request_trace=0;
 integer trace_file;
 initial trace_file=$fopen("retire-trace.log","w");
 integer transactions=0,response_retire_same=0,complete_retire_same=0;
 longint unsigned accept_rsp_hist[16]='{default:0},rsp_ret_hist[16]='{default:0};
 task automatic finish_group(input integer idx);
  integer outcome;
  if(group_size[idx]>0 && group_ret[idx]+group_cancel[idx]==group_size[idx])begin
   if(group_size[idx]==1)outcome=group_ret[idx]==1 ? 0:4;
   else if(group_ret[idx]==2)outcome=group_first[idx]==group_last[idx] ? 1:2;
   else outcome=group_ret[idx]==1 ? 3:5;
   group_total[outcome]++;
   if(group_inside[idx])group_window[outcome]++;
   group_size[idx]=0;
  end
 endtask
 always @(posedge u_test.clk) if(!u_test.rst)begin
  cyc++;
  if(u_test.retired[0].valid && u_test.retired[0].insn[31:20]==12'hb00 && u_test.retired[0].insn[6:0]==7'h73 && !finished)begin
   if(active)begin active=0;finished=1;end else begin
    active=1;live_at_start=0;for(int t=0;t<8;t++)if(alive[t])live_at_start++;
   end
  end
  win=active;take=0;
  for(int n=0;n<2;n++)begin
   tags[n]=`D.new_owner[n];pcs[n]=`D.fetch_pc[n];insns[n]=`D.fetch_insn[n];
   take[n]=`D.issue_fire && `D.ex_d[n].valid && `D.ex_d[n].owner==tags[n] && `D.ex_d[n].pc==pcs[n] && n<int'(`D.issue_count);
  end
  nissue=int'(take[0])+int'(take[1]);nret=int'(u_test.retired[0].valid)+int'(u_test.retired[1].valid);
  if(`D.issue_fire && nissue!=int'(`D.issue_count))$fatal(1,"Issue intent did not enter EX");
  pair_raw=`D.fetch_valid==3 && `D.decoded[0].write_rd && `D.decoded[0].rd!=0 &&
   ((`D.decoded[1].use_rs1 && `D.decoded[1].rs1==`D.decoded[0].rd)||(`D.decoded[1].use_rs2 && `D.decoded[1].rs2==`D.decoded[0].rd));
  pair_waw=`D.fetch_valid==3 && `D.decoded[0].write_rd && `D.decoded[0].rd!=0 && `D.decoded[1].write_rd && `D.decoded[1].rd==`D.decoded[0].rd;
  flush_reason=`D.flush_fetch||`D.flush_q||`D.branch_kill_q;
  branch_barrier=`D.fetch_valid[0] && (`D.decoded[0].kind inside {KindJal,KindJalr} || (`D.decoded[0].kind==KindBranch && (!`D.BranchAluPair || `D.fetch_next[0]!=`D.fetch_pc[0]+4)));
  serial_reason=branch_barrier||`D.serial_live||`D.irq_pending||`D.quiesce_i||(`D.fetch_valid[0]&&`D.head_serial);
  pressure_reason=!`D.issue_fire && (`D.ex_d[0].valid||`D.ex_d[1].valid);
  owner_reason=!`D.owner_ready || !(`D.issue_source_ok[0]&&`D.issue_source_ok[1]) || `D.div_block;
  if_reason=`D.fetch_valid!=3 || `D.fetch_pc[1]!=`D.fetch_pc[0]+4 || `D.fetch_next[0]!=`D.fetch_pc[1];
  type_reason=`D.fetch_valid[1] && (`D.decoded[1].kind!=KindAlu||`D.fetch_error[0]||`D.fetch_error[1]||`D.decoded[0].illegal||`D.decoded[1].illegal);
  hazard_reason=pair_raw||pair_waw;l1wait=!(`D.issue_source_ok[2]&&`D.issue_source_ok[3]);
  pair_semantic=!if_reason&&!type_reason&&!hazard_reason&&!l1wait&&!`D.head_serial&&
   (`D.decoded[0].kind inside {KindAlu,KindLoad,KindStore,KindM} || (`D.BranchAluPair&&`D.decoded[0].kind==KindBranch));
  if(win)begin
   window_cyc++;issues[nissue]++;retires[nret]++;
   mask=int'(flush_reason)|(int'(serial_reason)<<1)|(int'(pressure_reason)<<2)|(int'(owner_reason)<<3)|
    (int'(if_reason)<<4)|(int'(type_reason)<<5)|(int'(pair_raw)<<6)|(int'(pair_waw)<<7)|(int'(l1wait)<<8)|(int'(!`D.DualIssue)<<9);
   reason_masks[mask]++;
   for(int n=0;n<10;n++)if((mask>>n)&1)raw[n]++;
   if(nissue==2)bucket=0;
   else if(flush_reason)bucket=1;
   else if(serial_reason)bucket=2;
   else if(pressure_reason)bucket=3;
   else if(owner_reason)bucket=4;
   else if(if_reason)bucket=5;
   else if(type_reason)bucket=6;
   else if(hazard_reason)bucket=7;
   else if(l1wait)bucket=8;
   else if(!`D.DualIssue)bucket=9;
   else if(!pair_semantic)bucket=10;
   else bucket=11;
   primary[bucket]++;primary_by_issue[3*bucket+nissue]++;
   if(nissue<2)begin if(pair_semantic)supply_eligible_blocked++;else supply_ineligible++;end
   // Exactly match old 52210 primary EX-hold definition, separately from any EX hold.
   ov=int'(!`D.issue_fire&&!flush_reason&&!(`D.serial_live||`D.irq_pending||`D.quiesce_i||(`D.fetch_valid[0]&&`D.head_serial&&!`D.pipeline_empty))&&!`D.div_block&&(`D.ex_d[0].valid||`D.ex_d[1].valid))<<2;
   ov|=int'(`D.wb_q[0].valid&&!`D.wb_complete[0].done&&!`D.wb_complete[0].fault&&(`D.wb_q[0].dec.kind inside {KindLoad,KindStore}))<<1;
   ov|=int'(nret==0);overlap[ov]++;
   occ=int'(`D.ex_q[0].valid)|(int'(`D.ex_q[1].valid)<<1)|(int'(`D.mem_q[0].valid)<<2)|(int'(`D.mem_q[1].valid)<<3)|(int'(`D.wb_q[0].valid)<<4)|(int'(`D.wb_q[1].valid)<<5);occupancy[occ]++;overlap_occupancy[ov*64+occ]++;
   if(u_test.dov&&u_test.dorr&&`D.l_valid&&!`D.l_ready&&`D.l_request.owner!=`D.l_owner)begin turnover_opportunity++;if(nret==0)turnover_zero++;end
   if(ov&4)begin
    k=int'(!`D.ex_operands_ready[0]||(`D.ex_q[1].valid&&!`D.ex_operands_ready[1]))|
      (int'(`D.mem_q[0].valid||`D.mem_q[1].valid)<<1)|(int'(`D.wb_q[0].valid||`D.wb_q[1].valid)<<2);
    exhold_detail[k]++;
   end
   if(nissue==2)pair_issued++;if(nissue==1)scalar_issued++;
  end
  pre_core_killed=0;pre_branch_killed=0;pre_group_killed=0;
  if(`D.core_kill)pre_core_killed=8'hff;
  for(int n=0;n<2;n++)if(`D.ex_q[n].valid && `D.branch_kill_q)pre_branch_killed[`D.ex_q[n].owner]=1;
  if(`D.ex_move && `D.ex_q[1].valid && `D.ex_q[0].dec.kind==KindBranch &&
    (`D.ex_complete[0].fault || `D.ex_complete[0].next_pc!=`D.ex_q[0].pc+4))pre_group_killed[`D.ex_q[1].owner]=1;
  retired_edge=0;
  // Track native acceptance, response, core completion and retirement separately.
  if(u_test.dv&&u_test.dr)begin
   d_accept[u_test.owner]=cyc;d_response[u_test.owner]=0;d_complete[u_test.owner]=0;
   if(win)begin transactions++;if(last_accept!=0)begin k=int'(cyc)-last_accept;accept_gap_hist[k<15?k:15]++;end end
   last_accept=int'(cyc);
  end
  if(u_test.dov&&u_test.dorr)begin
   d_response[u_test.ro]=cyc;
   if(win)begin k=int'(cyc-d_accept[u_test.ro]);accept_rsp_hist[k<15?k:15]++;end
  end
  if(`D.l_done)d_complete[`D.l_owner]=cyc;
  for(int n=0;n<2;n++)if(u_test.retired[n].valid)begin
   k=int'(`D.wb_q[n].owner);
   if(!alive[k]||saved_pc[k]!==u_test.retired[n].pc||saved_insn[k]!==u_test.retired[n].insn)$fatal(1,"Issue/retire stable identity");
   retired_edge[k]=1;all_retire++;
   if(win)begin retired++;actual_retired[lane[k]]++;$fdisplay(trace_file,"%08h %08h %08h",u_test.retired[n].pc,u_test.retired[n].insn,u_test.retired[n].next_pc);end
   if(u_test.retired[n].mem_rmask!=0||u_test.retired[n].mem_wmask!=0)begin
    if(d_accept[k]==0||d_response[k]==0)$fatal(1,"Memory retired without accepted response");
    if(win)begin
     integer delay;delay=int'(cyc-d_response[k]);rsp_ret_hist[delay<15?delay:15]++;
     if(cyc==d_response[k])response_retire_same++;
     if(cyc==d_complete[k])complete_retire_same++;
     if(request_trace<16)begin request_trace++;
      $display("V2_TX age=%0d owner=%0d pc=%h issue=%0d accept=%0d response=%0d complete=%0d retire=%0d occupancy=%0d overlap=%0d",born[k],k,saved_pc[k],born_cycle[k],d_accept[k],d_response[k],d_complete[k],cyc,occ,ov);
     end
    end
   end
   group_ret[gid[k]%16]++;
   if(group_ret[gid[k]%16]==1)group_first[gid[k]%16]=cyc;
   group_last[gid[k]%16]=cyc;finish_group(int'(gid[k]%16));alive[k]=0;
  end
  #1;
  // Verify physical registered acceptance, not a combinational request statistic.
  for(int n=0;n<2;n++)if(take[n])begin
   k=int'(tags[n]);
   if(!`D.ex_q[n].valid||`D.ex_q[n].owner!==tags[n]||`D.ex_q[n].pc!==pcs[n])$fatal(1,"Accepted Issue not latched");
   if(alive[k])$fatal(1,"Tag reused while an instruction remains live");
  end
  if(nissue!=0)begin
   group_seq++;k=int'(group_seq%16);if(group_size[k]!=0)$fatal(1,"group observer capacity alias");
   group_label[k]=group_seq;group_size[k]=nissue;group_ret[k]=0;group_cancel[k]=0;group_first[k]=0;group_last[k]=0;group_inside[k]=win;
   for(int n=0;n<2;n++)if(take[n])begin
    k=int'(tags[n]);tag_seq++;born[k]=tag_seq;gid[k]=group_seq;alive[k]=1;lane[k]=n;
    saved_pc[k]=pcs[n];saved_insn[k]=insns[n];born_cycle[k]=cyc;
    if(win)begin accepted++;actual_accepted[n]++;end
   end
  end
  post_live=0;
  for(int n=0;n<2;n++)begin
   if(`D.ex_q[n].valid)post_live[`D.ex_q[n].owner]=1;
   if(`D.mem_q[n].valid)post_live[`D.mem_q[n].owner]=1;
   if(`D.wb_q[n].valid)post_live[`D.wb_q[n].owner]=1;
  end
  for(int t=0;t<8;t++)if(alive[t]&&!post_live[t])begin
   if(win)begin
    integer reason;
    reason=pre_core_killed[t] ? 0:pre_branch_killed[t] ? 1:pre_group_killed[t] ? 2:3;
    if(reason==3)$fatal(1,"cancelled identity without legal control event");
    cancelled++;cancel_lane[lane[t]]++;cancellation_reason[reason]++;
    if(group_size[gid[t]%16]==2)cancel_dual++;else cancel_single++;
   end
   group_cancel[gid[t]%16]++;finish_group(int'(gid[t]%16));alive[t]=0;
  end
  if(win)begin live_at_end=0;for(int t=0;t<8;t++)if(alive[t])live_at_end++;end
 end
 final begin
  longint unsigned sum;$fclose(trace_file);sum=0;
  if($test$plusargs("issue_negative"))issues[1]++;for(int n=0;n<12;n++)sum+=primary[n];
  if(!finished||sum!=window_cyc||issues[0]+issues[1]+issues[2]!=window_cyc||retires[0]+retires[1]+retires[2]!=window_cyc||retires[1]+2*retires[2]!=retired||issues[1]+2*issues[2]!=accepted||live_at_start+accepted!=retired+cancelled+live_at_end)$fatal(1,"Issue conservation/window coverage");
  $display("V2_ACCEPT cycles=%0d issue0=%0d issue1=%0d issue2=%0d accepted=%0d retired=%0d cancelled=%0d live_start=%0d live_end=%0d lane0=%0d lane1=%0d ret0=%0d ret1=%0d ret2=%0d eligible_blocked=%0d ineligible=%0d",window_cyc,issues[0],issues[1],issues[2],accepted,retired,cancelled,live_at_start,live_at_end,actual_accepted[0],actual_accepted[1],retires[0],retires[1],retires[2],supply_eligible_blocked,supply_ineligible);
  for(int n=0;n<12;n++)$display("V2_PAIR_REASON bucket=%0d cycles=%0d",n,primary[n]);
  for(int n=0;n<36;n++)if(primary_by_issue[n])$display("V2_PRIMARY_SPLIT bucket=%0d issue=%0d cycles=%0d",n/3,n%3,primary_by_issue[n]);
  for(int n=0;n<1024;n++)if(reason_masks[n])$display("V2_REASON_MASK mask=%0d cycles=%0d",n,reason_masks[n]);
  for(int n=0;n<10;n++)$display("V2_RAW_REASON bit=%0d cycles=%0d",n,raw[n]);
  for(int n=0;n<8;n++)$display("V2_OVERLAP mask=%0d cycles=%0d ex_detail=%0d",n,overlap[n],exhold_detail[n]);
  for(int n=0;n<64;n++)if(occupancy[n]!=0)$display("V2_OCC bits=%0d cycles=%0d",n,occupancy[n]);
  for(int n=0;n<512;n++)if(overlap_occupancy[n])$display("V2_CROSS mask=%0d occupancy=%0d cycles=%0d",n/64,n%64,overlap_occupancy[n]);
  for(int n=0;n<16;n++)if(accept_gap_hist[n])$display("V2_ACCEPT_GAP delay=%0d count=%0d",n,accept_gap_hist[n]);
  $display("V2_TURNOVER opportunity=%0d zero_retire=%0d",turnover_opportunity,turnover_zero);
  for(int n=0;n<6;n++)$display("V2_GROUP outcome=%0d all=%0d window=%0d",n,group_total[n],group_window[n]);
  for(int n=0;n<16;n++)if(accept_rsp_hist[n]||rsp_ret_hist[n])$display("V2_LAT delay=%0d accept_response=%0d response_retire=%0d",n,accept_rsp_hist[n],rsp_ret_hist[n]);
  if(cancel_dual+cancel_single!=cancelled)$fatal(1,"group cancellation accounting");
  $display("V2_CANCEL total=%0d dual_group_instructions=%0d single_group_instructions=%0d corekill=%0d registered_redirect=%0d samegroup_taken=%0d unknown=%0d lane0=%0d lane1=%0d",cancelled,cancel_dual,cancel_single,cancellation_reason[0],cancellation_reason[1],cancellation_reason[2],cancellation_reason[3],cancel_lane[0],cancel_lane[1]);
  $display("V2_MEM_PHASE transactions=%0d same_response_retire=%0d same_complete_retire=%0d",transactions,response_retire_same,complete_retire_same);
 end
 `undef D
endmodule
module tb_issue_analysis_single;tb_issue_analysis #(.Single(1)) u_test();endmodule
