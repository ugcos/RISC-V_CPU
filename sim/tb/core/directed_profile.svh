// TB-only all-run observation, never mixed with CoreMark's timer window.
longint unsigned dp_ret[3]='{default:0},dp_cycles=0,dp_issue=0,dp_raw=0,dp_owner=0;
longint unsigned dp_div=0,dp_mul=0,dp_lsu=0,dp_head=0,dp_serial=0,dp_redirect=0;
always @(posedge clk) if(!rst && $test$plusargs("profile_directed"))begin
 dp_cycles++;dp_ret[int'(retired[0].valid)+int'(retired[1].valid)]++;
 if(u_dut.issue_fire)dp_issue++;
 if(u_dut.fetch_valid[0] && !(u_dut.source_ready[0]&&u_dut.source_ready[1]))dp_raw++;
 if(!u_dut.owner_ready)dp_owner++;
 if(u_dut.m_busy)begin if(u_dut.div_block)dp_div++;else dp_mul++;end
 if(u_dut.l_busy)dp_lsu++;
 if(u_dut.wb_q[0].valid && !u_dut.wb_complete[0].done)dp_head++;
 if(u_dut.serial_live)dp_serial++;
 if(u_dut.branch_redirect)dp_redirect++;
end
final if($test$plusargs("profile_directed"))
 $display("V2_DIRECTED window=all_run cycles=%0d ret0=%0d ret1=%0d ret2=%0d issue=%0d raw=%0d owner=%0d mul=%0d div=%0d lsu=%0d head=%0d serial=%0d redirects=%0d",
 dp_cycles,dp_ret[0],dp_ret[1],dp_ret[2],dp_issue,dp_raw,dp_owner,dp_mul,dp_div,dp_lsu,dp_head,dp_serial,dp_redirect);
