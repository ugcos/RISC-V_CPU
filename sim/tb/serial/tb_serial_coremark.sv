`timescale 1ns/1ps
// T077 serial-top CoreMark harness. Copy of tb/platform/tb_board_coremark.sv plus:
// architectural retirement log (pc insn next_pc, for cross-CPU identity), the
// benchmark window measured from the two mcycle reads, and a trap watchdog.
// The DUT module name is board_top_pg100 for both the T077 and the CPU2 top.
module tb_serial_coremark #(parameter bit DBypassP = 0, CacheEnableP = 1);
  parameter integer MaxCycles = 12000000;
  logic clk=0;
  always #(500.0/27.0) clk=~clk;
  wire tx,led;
  integer console,arch,characters=0;
  logic [7:0] received;
  logic [63:0] clocks=0,retired=0,window_start=0,window_cycles=0,window_retired=0,retired_at_start=0;
  integer mcycle_reads=0;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  board_top_pg100 #(.Baud(12500000),.BtbEntries(64),.RasDepth(8),.DBypass(DBypassP),.CacheEnable(CacheEnableP)) u_dut(.clk27_i(clk),.key_n_i(1'b1),.uart_tx_o(tx),.led_o(led));
  initial console=$fopen("console.log","w");
  initial arch=$fopen("architectural.log","w");
  initial forever begin
    @(negedge tx);#40;
    if(tx!==0) $fatal(1,"CoreMark board UART start bit");
    for(int n=0;n<8;n++) begin #80;received[n]=tx;end
    #80;
    if(tx!==1 || $isunknown(received)) $fatal(1,"CoreMark board UART data/stop bit");
    $fwrite(console,"%c",received);characters++;
  end
  always @(posedge u_dut.clk) if(!u_dut.rst) begin
    clocks++;
    for(int n=0;n<2;n++) if(u_dut.retired[n].valid) begin
      retired++;
      $fwrite(arch,"%08x %08x %08x\n",u_dut.retired[n].pc,u_dut.retired[n].insn,u_dut.retired[n].next_pc);
      if(u_dut.retired[n].insn[6:0]==7'h73 && u_dut.retired[n].insn[31:20]==12'hb00 && u_dut.retired[n].insn[14:12]!=0) begin
        mcycle_reads++;
        if(mcycle_reads==1) begin window_start=clocks; retired_at_start=retired; end
        if(mcycle_reads==2) begin window_cycles=clocks-window_start; window_retired=retired-retired_at_start; end
      end
    end
    if(u_dut.u_cpu.trap_o) $fatal(1,"SERIAL_TRAP pc=%h cause=%h tval=%h",u_dut.u_cpu.trap_pc_o,u_dut.u_cpu.trap_cause_o,u_dut.u_cpu.trap_tval_o);
    if(clocks%1000000==0) $display("V2_PROGRESS board_cycles=%0d retired=%0d",clocks,retired);
    if(clocks>MaxCycles) $fatal(1,"CoreMark board timeout");
  end
  initial begin
    wait(led===1);wait(u_dut.uart_ready);#100;
    if(characters<200) $fatal(1,"CoreMark board console missing");
    if(mcycle_reads!=2) $fatal(1,"benchmark window mcycle reads=%0d",mcycle_reads);
    $display("SERIAL_WINDOW cycles=%0d retired=%0d total_retired=%0d",window_cycles,window_retired,retired);
    $fclose(console);$fclose(arch);$display("V2_PASS checks=%0d",characters);$finish;
  end
  initial begin #2000000000;$fatal(1,"CoreMark board clock/boot timeout");end
endmodule
module tb_serial_t077; tb_serial_coremark #(.DBypassP(0)) test(); endmodule
module tb_serial_t077_dbypass; tb_serial_coremark #(.DBypassP(1)) test(); endmodule
module tb_serial_t077_nocache; tb_serial_coremark #(.CacheEnableP(0)) test(); endmodule
