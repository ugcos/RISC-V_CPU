// TB-only: window is timed==1 at the same sampling edge as existing V2_PROFILE.
// Raw bins overlap. Primary Issue blockers use the stated first-match priority.
longint unsigned p_ret[3]='{default:0},p_primary[8]='{default:0};
longint unsigned p_empty=0,p_credit=0,p_pending=0,p_owner=0,p_raw=0,p_waw_pair=0;
longint unsigned p_mul=0,p_div=0,p_lsu=0,p_head=0,p_head_m=0,p_head_lsu=0;
longint unsigned p_resolve=0,p_match=0,p_redirect=0,p_flush=0,p_recovery=0,p_serial=0;
longint unsigned p_issue[3]='{default:0},p_old_count=0,p_unready_owner=0;
integer p_n,p_bucket;
logic p_pair_waw,p_pair_raw,p_recovering=0;
task automatic sample_profile;
 if(!rst && timed) begin
  p_n=int'(retired[0].valid)+int'(retired[1].valid);p_ret[p_n]++;
  p_n=u_cpu.issue_fire ? int'(u_cpu.issue_count):0;p_issue[p_n]++;
  if(u_cpu.fetch_valid==0)p_empty++;
  if(!iv && !u_cpu.u_fetch.stop_i && !u_cpu.u_fetch.flush_i && u_cpu.u_fetch.used+2>8)p_credit++;
  if(|u_cpu.u_fetch.pending_q)p_pending++;
  if(!u_cpu.owner_ready)p_owner++;
  if(u_cpu.fetch_valid[0] && !(u_cpu.source_ready[0] && u_cpu.source_ready[1]))p_raw++;
  if(u_cpu.fetch_valid[0] && !(u_cpu.issue_source_ok[0] && u_cpu.issue_source_ok[1]))p_unready_owner++;
  p_pair_waw=u_cpu.fetch_valid==3 && u_cpu.decoded[0].write_rd && u_cpu.decoded[1].write_rd &&
    u_cpu.decoded[0].rd!=0 && u_cpu.decoded[0].rd==u_cpu.decoded[1].rd;
  p_pair_raw=u_cpu.fetch_valid==3 && u_cpu.decoded[0].write_rd && u_cpu.decoded[0].rd!=0 &&
    ((u_cpu.decoded[1].use_rs1 && u_cpu.decoded[0].rd==u_cpu.decoded[1].rs1) ||
     (u_cpu.decoded[1].use_rs2 && u_cpu.decoded[0].rd==u_cpu.decoded[1].rs2));
  if(p_pair_waw)p_waw_pair++;
  if(u_cpu.m_busy) begin if(u_cpu.div_block)p_div++;else p_mul++;end
  if(u_cpu.l_busy)p_lsu++;
  if(u_cpu.wb_q[0].valid && !u_cpu.wb_complete[0].done && !u_cpu.wb_complete[0].fault)begin
    p_head++;
    if(u_cpu.wb_q[0].dec.kind==KindM)p_head_m++;
    if(u_cpu.wb_q[0].dec.kind inside {KindLoad,KindStore})p_head_lsu++;
  end
  if(u_cpu.ex_move && u_cpu.ex_q[0].dec.kind inside {KindBranch,KindJal,KindJalr})begin
    p_resolve++;
    if(u_cpu.ex_complete[0].next_pc==u_cpu.ex_q[0].predicted_next)p_match++;
  end
  if(u_cpu.branch_redirect)begin p_redirect++;p_recovering=1;end
  if(p_recovering)begin p_recovery++;if(u_cpu.issue_fire)p_recovering=0;end
  if(u_cpu.flush_fetch || u_cpu.flush_q || u_cpu.branch_kill_q)p_flush++;
  if(u_cpu.serial_live || (u_cpu.fetch_valid[0] && u_cpu.head_serial))p_serial++;
  // These categories form a complete partition, NOT independent counterfactual savings.
  if(u_cpu.issue_fire)p_bucket=0;
  else if(u_cpu.flush_fetch || u_cpu.flush_q || u_cpu.branch_kill_q)p_bucket=1;
  else if(u_cpu.serial_live || u_cpu.irq_pending || u_cpu.quiesce_i ||
    (u_cpu.fetch_valid[0] && u_cpu.head_serial && !u_cpu.pipeline_empty))p_bucket=2;
  else if(u_cpu.div_block)p_bucket=3;
  else if(u_cpu.ex_d[0].valid || u_cpu.ex_d[1].valid)p_bucket=4;
  else if(!u_cpu.fetch_valid[0])p_bucket=5;
  else if(!(u_cpu.issue_source_ok[0] && u_cpu.issue_source_ok[1]))p_bucket=6;
  else p_bucket=7;
  p_primary[p_bucket]++;
end
endtask
final begin
  if(timing_finished) begin
    if($test$plusargs("profile_negative")) p_ret[0]++; // detection calibration only
    if(p_ret[0]+p_ret[1]+p_ret[2]!=timed_cycles || p_ret[1]+2*p_ret[2]!=timed_retired ||
       p_ret[2]!=timed_dual) $fatal(1,"profile retirement/window identity");
    p_old_count=0;for(int n=0;n<8;n++)p_old_count+=p_primary[n];
    if(p_old_count!=timed_cycles) $fatal(1,"profile blocker partition");
    $display("V2_DETAIL ret0=%0d ret1=%0d ret2=%0d issue0=%0d issue1=%0d issue2=%0d fifo_empty=%0d fifo_credit=%0d if_pending=%0d owner_exhausted=%0d raw_unready=%0d source_block=%0d pair_waw=%0d mul_busy=%0d div_busy=%0d lsu_busy=%0d wb_head=%0d wb_head_m=%0d wb_head_lsu=%0d resolve=%0d prediction_match=%0d redirect=%0d flush=%0d redirect_window=%0d serial=%0d",
      p_ret[0],p_ret[1],p_ret[2],p_issue[0],p_issue[1],p_issue[2],p_empty,p_credit,p_pending,p_owner,p_raw,p_unready_owner,p_waw_pair,
      p_mul,p_div,p_lsu,p_head,p_head_m,p_head_lsu,p_resolve,p_match,p_redirect,p_flush,p_recovery,p_serial);
    $display("V2_BLOCKERS issue=%0d flush=%0d serial=%0d div=%0d ex_hold=%0d fetch=%0d source=%0d other_owner=%0d",
      p_primary[0],p_primary[1],p_primary[2],p_primary[3],p_primary[4],p_primary[5],p_primary[6],p_primary[7]);
  end
end
