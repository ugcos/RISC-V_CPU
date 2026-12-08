`timescale 1ns/1ps
// Inject exactly one illegal fetched instruction AFTER mtvec programming.
// Decode actual serial pin; no UART/internal CSR values used as expected text.
module tb_board_trap_uart;
  logic clk=0;always #(500.0/27.0) clk=~clk;
  wire tx,led;logic [7:0] received;integer chars=0;
  string expected="V2_TRAP mcause=00000002 mepc=8000001c mtval=00000000\n";
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  board_top_pg100 #(.Baud(12500000),.BtbEntries(32),.RasDepth(8)) u_dut(
    .clk27_i(clk),.key_n_i(1'b1),.uart_tx_o(tx),.led_o(led));
  initial begin
    wait(!u_dut.rst);
    do @(negedge u_dut.clk);while(!(u_dut.u_cpu.fetch_valid[0] && u_dut.u_cpu.fetch_pc[0]==32'h8000001c));
    force u_dut.u_cpu.fetch_insn[0]=32'b0;
    do @(posedge u_dut.clk);while(!u_dut.u_cpu.issue_fire);
    @(negedge u_dut.clk);release u_dut.u_cpu.fetch_insn[0];
  end
  initial forever begin
    @(negedge tx);#40;if(tx!==0)$fatal(1,"trap UART start");
    for(int n=0;n<8;n++)begin #80;received[n]=tx;end
    #80;
    if(tx!==1 || received!==expected[chars])$fatal(1,"trap UART literal mismatch at %d got %h",chars,received);
    chars++;
    if(chars==expected.len())begin
      if(led)$fatal(1,"Trap claimed success LED");
      $display("V2_TRAP_UART literal_fields=1 characters=%0d",chars);
      $display("V2_PASS checks=%0d",chars);$finish;
    end
  end
  initial begin #1000000;$fatal(1,"Trap UART timeout");end
endmodule
