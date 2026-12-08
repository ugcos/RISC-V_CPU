`timescale 1ns/1ps
module tb_board_top;
  logic clk=0,key_n=1;
  always #(500.0/27.0) clk=~clk;
  wire tx,led;
  integer checks=0,characters=0;
  logic [7:0] received;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  // 8 CPU clocks/bit for this functional test only. Production default115200.
  board_top_pg100 #(.Baud(12500000)) u_dut(.clk27_i(clk),.key_n_i(key_n),.uart_tx_o(tx),.led_o(led));
  initial forever begin
    @(negedge tx);#40;
    if(tx!==0) $fatal(1,"UART board start bit");
    for(int bit_number=0;bit_number<8;bit_number++) begin
      #80;received[bit_number]=tx;
    end
    #80;
    if(tx!==1) $fatal(1,"UART board stop bit");
    case(characters%3)
      0:if(received!==86) $fatal(1,"UART missing V");
      1:if(received!==50) $fatal(1,"UART missing2");
      2:if(received!==10) $fatal(1,"UART missing newline");
    endcase
    characters++;checks+=10;
  end
  initial begin
    wait(led===1);checks++;
    // Completion follows acceptance of the last UART byte, not its last bit.
    // Request a warm reset while that accepted byte is still being drained.
    #1;key_n=0;
    wait(led===0);
    if(characters!=3) $fatal(1,"Board warm reset lost/duplicated accepted console bytes");checks++;
    repeat(10) @(negedge clk);key_n=1;
    wait(led===1);wait(characters==6);#100;
    if(characters!=6) $fatal(1,"Board restarted with stale/extra UART bytes");checks++;
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #100000;$fatal(1,"Board program did not complete");end
endmodule
