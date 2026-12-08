`timescale 1ns/1ps
module tb_board_io;
  logic clk=0;
  always #5 clk=~clk;
  logic uart_rst=1,valid=0;
  logic [7:0] data=0;
  wire ready,tx;
  logic locked=0,key_n=1,quiet=0,uart_idle=1;
  wire cpu_rst,quiesce;
  integer checks=0;
  uart_tx #(.ClockHz(800),.Baud(100)) u_uart(.clk_i(clk),.rst_i(uart_rst),
    .valid_i(valid),.ready_o(ready),.data_i(data),.tx_o(tx));
  board_reset_ctrl u_reset(.clk_i(clk),.locked_i(locked),.key_n_i(key_n),
    .quiescent_i(quiet),.uart_idle_i(uart_idle),.rst_o(cpu_rst),.quiesce_o(quiesce),.cold_rst_o());
  task automatic send_byte(input [7:0] value);
    logic [9:0] frame;
    frame={1'b1,value,1'b0};
    @(negedge clk);valid=1;data=value;
    if(!ready) $fatal(1,"UART idle not ready");
    @(posedge clk);#1;
    if(ready || tx!==0) $fatal(1,"UART did not accept/start exactly one frame");checks++;
    @(negedge clk);valid=0;data=~value;
    repeat(3) @(posedge clk);
    #1;
    for(int bit_number=0;bit_number<10;bit_number++) begin
      if(tx!==frame[bit_number] || ready) $fatal(1,"UART bit/frame timing %0d got%0b expected%0b",bit_number,tx,frame[bit_number]);
      checks++;
      if(bit_number!=9) begin
        // Present a second byte while busy; it must not overwrite the frame.
        @(negedge clk);valid=1;
        repeat(8) @(posedge clk);#1;
      end
    end
    @(negedge clk);valid=0;
    repeat(5) @(posedge clk);#1;
    if(!ready || tx!==1) $fatal(1,"UART frame did not finish/return idle");checks++;
  endtask
  initial begin
    repeat(3) @(negedge clk);uart_rst=0;locked=1;
    send_byte(8'h00);send_byte(8'hff);send_byte(8'ha5);send_byte(8'h5a);
    wait(!cpu_rst);@(negedge clk);key_n=0;
    repeat(10) begin
      @(posedge clk);#1;
      if(cpu_rst) $fatal(1,"Warm reset erased nonquiescent accepted work");checks++;
    end
    if(!quiesce) $fatal(1,"Warm reset failed to request quiescence");checks++;
    @(negedge clk);quiet=1;uart_idle=0;
    repeat(5) begin @(posedge clk);#1;if(cpu_rst) $fatal(1,"Warm reset dropped accepted UART byte");checks++;end
    @(negedge clk);uart_idle=1;
    repeat(2) @(posedge clk);#1;
    if(!cpu_rst) $fatal(1,"Drained reset never asserted");checks++;
    @(negedge clk);key_n=1;
    repeat(8) @(posedge clk);#1;
    if(cpu_rst||quiesce) $fatal(1,"Warm reset release stuck");checks++;
    // A released request cannot abort the drain and resurrect old execution.
    @(negedge clk);quiet=0;key_n=0;
    repeat(4) @(posedge clk);
    @(negedge clk);key_n=1;
    repeat(6) @(posedge clk);#1;
    if(cpu_rst||!quiesce) $fatal(1,"Pending warm reset failed to wait for quiet");checks++;
    @(negedge clk);quiet=1;
    repeat(6) @(posedge clk);#1;
    if(cpu_rst||quiesce) $fatal(1,"Released drained reset failed to restart");checks++;
    @(negedge clk);locked=0;#1;
    if(!cpu_rst) $fatal(1,"Lost clock lock did not force cold reset");checks++;
    locked=1;repeat(2) @(posedge clk);#1;
    if(!cpu_rst) $fatal(1,"Cold reset release not synchronized/delayed");checks++;
    repeat(8) @(posedge clk);#1;
    if(cpu_rst) $fatal(1,"Cold reset failed to release");checks++;
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #100000;$fatal(1,"board IO timeout");end
endmodule
