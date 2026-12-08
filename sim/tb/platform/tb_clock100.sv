`timescale 1ns/1ps
module tb_clock100;
  logic clk=0,rst=1;
  always #(500.0/27.0) clk=~clk;
  wire cpu_clk,locked;
  integer checks=0;
  pango_clock100 u_dut(.clk_i(clk),.rst_i(rst),.clk_o(cpu_clk),.locked_o(locked));
  task automatic measure;
    realtime start_time,previous_time,now_time,elapsed;
    wait(locked===1'b1);
    repeat(20) @(posedge cpu_clk);
    start_time=$realtime;previous_time=start_time;
    repeat(810) begin
      @(posedge cpu_clk);now_time=$realtime;
      // Fractional division can modulate edge spacing. Measure the average
      // over complete divider patterns, and reject a missing/extra long cycle.
      if(now_time-previous_time<9.0 || now_time-previous_time>11.0)
        $fatal(1,"100MHz clock period outside bounded fractional jitter: %0.3f",now_time-previous_time);
      if(!locked) $fatal(1,"PLL lost lock during stable input");
      previous_time=now_time;checks++;
    end
    elapsed=$realtime-start_time;
    if(elapsed<8098.0 || elapsed>8102.0)
      $fatal(1,"100MHz average frequency wrong elapsed=%0.3f expected8100ns",elapsed);
    checks++;
  endtask
  initial begin
    #100;rst=0;measure();
    @(negedge clk);rst=1;
    #100;
    if(locked!==1'b0) $fatal(1,"PLL reset did not clear lock");checks++;
    rst=0;measure();
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #1000000;$fatal(1,"PLL lock/frequency timeout");end
endmodule
