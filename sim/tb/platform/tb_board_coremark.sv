`timescale 1ns/1ps
// Full board datapath with accelerated UART; functional CRC calibration only.
module tb_board_coremark;
  parameter integer BtbEntries=16,RasDepth=0;
  logic clk=0;
  always #(500.0/27.0) clk=~clk;
  wire tx,led;
  integer console,characters=0;
  logic [7:0] received;
  logic [63:0] clocks=0;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  board_top_pg100 #(.Baud(12500000),.BtbEntries(BtbEntries),.RasDepth(RasDepth)) u_dut(
    .clk27_i(clk),.key_n_i(1'b1),.uart_tx_o(tx),.led_o(led));
  initial console=$fopen("console.log","w");
  initial forever begin
    @(negedge tx);#40;
    if(tx!==0) $fatal(1,"CoreMark board UART start bit");
    for(int n=0;n<8;n++) begin #80;received[n]=tx;end
    #80;
    if(tx!==1 || $isunknown(received)) $fatal(1,"CoreMark board UART data/stop bit");
    $fwrite(console,"%c",received);characters++;
  end
  initial begin
    wait(led===1);wait(u_dut.uart_ready);#100;
    if(characters<200) $fatal(1,"CoreMark board console missing");
    $fclose(console);$display("V2_PASS checks=%0d",characters);$finish;
  end
  always @(posedge u_dut.clk) begin
    clocks++;
    if(clocks%100000==0) $display("V2_PROGRESS board_cycles=%0d",clocks);
    if(clocks>10000000) $fatal(1,"CoreMark board timeout");
  end
  initial begin #200000000;$fatal(1,"CoreMark board clock/boot timeout");end
endmodule
module tb_board_coremark_btb32_ras8;
  tb_board_coremark #(.BtbEntries(32),.RasDepth(8)) u_test();
endmodule
