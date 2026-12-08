`timescale 1ns/1ps
// Real instructions/real zero-effect RAM error. Only response backpressure is
// controlled to align an older fault with a younger M execution/completion.
module tb_cpu_m_cancel;
  tb_cpu u_test();
  integer cancellations=0,overlap=0;
  logic [2:0] cancelled_owner;
  initial begin
    force u_test.allow_dr=1'b0;
    wait(!u_test.rst);
    for(int n=0;n<2;n++) begin
      do @(negedge u_test.clk);
      while(!(u_test.d_pending && u_test.d_expected_error && u_test.u_dut.m_busy &&
        (n==0 ? u_test.u_dut.u_m.state_q==2 : u_test.u_dut.m_rsp_valid)));
      cancelled_owner=u_test.u_dut.m_owner;
      if(n==1) overlap++;
      release u_test.allow_dr;u_test.allow_dr=1;
      @(posedge u_test.clk);
      if(!u_test.trapped || u_test.trap_cause!=5 || !u_test.u_dut.core_kill)
        $fatal(1,"missing older real load fault during M");
      if(n==1 && !u_test.u_dut.m_rsp_valid) $fatal(1,"missing M completion/fault overlap");
      #1;
      if(!u_test.u_dut.u_m.kill_valid_i || u_test.u_dut.u_m.kill_owner_i!==cancelled_owner)
        $fatal(1,"lost delayed M cancel identity");
      cancellations++;
      if(n==0) force u_test.allow_dr=1'b0;
    end
    if(cancellations!=2 || overlap!=1) $fatal(1,"missing M cancellation scenarios");
    $display("V2_M_CANCEL real_faults=%0d completion_overlap=%0d",cancellations,overlap);
  end
endmodule
