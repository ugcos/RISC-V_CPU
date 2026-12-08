`timescale 1ns/1ps
// Control-boundary injection only; real traps/late M/Owner reuse are exercised
// separately by the integration/ISS suite. This is not an instruction test.
module tb_cpu_cancel_boundary;
  logic clk=0,rst=1;
  integer checks=0;
  always #5 clk=~clk;
  cpu u_dut(.clk_i(clk),.rst_i(rst),.quiesce_i(1'b0),.quiescent_o(),
    .i_req_valid_o(),.i_req_ready_i(1'b0),.i_req_addr_o(),.i_req_id_o(),
    .i_rsp_valid_i(1'b0),.i_rsp_ready_o(),.i_rsp_data_i(64'b0),.i_rsp_error_i(2'b0),.i_rsp_id_i(1'b0),
    .d_req_valid_o(),.d_req_ready_i(1'b0),.d_req_addr_o(),.d_req_data_o(),.d_req_write_o(),
    .d_req_mask_o(),.d_req_size_o(),.d_req_owner_o(),.d_rsp_valid_i(1'b0),.d_rsp_ready_o(),
    .d_rsp_data_i(32'b0),.d_rsp_error_i(1'b0),.d_rsp_owner_i(3'b0),
    .sync_o(),.sync_i(1'b0),.time_i(64'b0),.irq_software_i(1'b0),.irq_timer_i(1'b0),
    .irq_external_i(1'b0),.retire_o(),.trap_o(),.trap_pc_o(),.trap_cause_o(),.trap_tval_o());
  initial begin
    repeat(3) @(negedge clk);
    rst=0;
    @(negedge clk);
    force u_dut.core_kill=1'b1;
    force u_dut.m_busy=1'b1;
    force u_dut.m_owner=3'd3;
    // The injected outstanding identities must also be allocated. Keep the
    // production Owner assertions active rather than bypassing their checks.
    force u_dut.u_owners.busy_q=8'h18;
    #1;
    if(u_dut.u_m.kill_valid_i!==0) $fatal(1,"M cancel must not combinationally suppress completion");
    checks++;
    @(posedge clk);#1;
    if(u_dut.u_m.kill_valid_i!==1 || u_dut.u_m.kill_owner_i!==3) $fatal(1,"registered M cancel identity");
    checks++;
    @(negedge clk);
    force u_dut.core_kill=1'b0;
    force u_dut.m_owner=3'd4;
    #1;
    if(u_dut.u_m.kill_valid_i!==1 || u_dut.u_m.kill_owner_i!==3) $fatal(1,"M cancel identity changed between edges");
    checks++;
    @(posedge clk);#1;
    if(u_dut.u_m.kill_valid_i!==0) $fatal(1,"M cancel pulse did not finish");
    checks++;
    release u_dut.core_kill;release u_dut.m_busy;release u_dut.m_owner;
    release u_dut.u_owners.busy_q;
    @(negedge clk);rst=1;
    @(posedge clk);#1;
    if(u_dut.u_m.kill_valid_i!==0) $fatal(1,"M cancel reset");
    checks++;
    $display("V2_PASS checks=%0d",checks);$finish;
  end
endmodule
