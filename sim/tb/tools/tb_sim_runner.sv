`timescale 1ns/1ps
// Tool semantics/negative controls only; not a replacement Vendor RAM model.
module tb_sim_runner;
  logic gate, data_value, output_value;
  integer executions=0;
  always @(*) begin
    if(gate) begin
      #0.1 output_value=output_value;
    end else begin
      #0.1 output_value=data_value;
    end
    executions++;
  end
  initial begin
    gate=0;data_value=0;
    #1 gate=1;
    #1 data_value=1;
    #1 gate=0;
    #1;
    if($test$plusargs("hang")) forever #1;
    if($test$plusargs("fault")) $fatal(1,"intentional runner negative control");
    if(output_value!==1 || executions<3 || executions>5)
      $fatal(1,"delayed implicit sensitivity mismatch count=%0d",executions);
    $display("V2_PASS checks=2 delayed_process_executions=%0d",executions);
    $finish;
  end
endmodule
