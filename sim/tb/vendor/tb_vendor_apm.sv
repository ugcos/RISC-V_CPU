`timescale 1ns/1ps
// Native signed 25x18 APM sanity/CE test, not yet an RV32 32x32 mapping.
module tb_vendor_apm;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1, ce=1;
  logic signed [24:0] x=0;
  logic signed [17:0] y=0;
  wire [47:0] p;
  GTP_GRS GRS_INST (.GRS_N(1'b1));
  GTP_APM_E2 #(.GRS_EN("FALSE"), .X_REG(1), .Y_REG(1),
    .MULT_REG(1), .USE_POSTADD(0)) u_apm (
    .CLK(clk), .X({5'b0,x}), .Y(y), .P(p), .CPO(), .COUT(), .CXO(), .CXBO(),
    .CXI(30'b0), .CXBI(25'b0), .XB(25'b0), .Z(48'b0), .CPI(48'b0),
    .CIN(1'b0), .MODEY(3'b0), .MODEZ(4'b0), .MODEIN(5'b00010),
    .CEX1(ce), .CEX2(ce), .CEX3(ce), .CEXB(ce), .CEY1(ce), .CEY2(ce),
    .CEZ(ce), .CEPRE(ce), .CEM(ce), .CEP(ce),
    .CEMODEY(ce), .CEMODEZ(ce), .CEMODEIN(ce),
    .RSTX(rst), .RSTXB(rst), .RSTY(rst), .RSTZ(rst), .RSTPRE(rst),
    .RSTM(rst), .RSTP(rst), .RSTMODEY(rst), .RSTMODEZ(rst), .RSTMODEIN(rst)
  );
  integer checks=0;
  logic signed [47:0] stage0=0, stage1=0;
  // Independent expected pipeline updated from public configuration/port values.
  task automatic cycle(input logic enable, input logic signed [24:0] a,
                       input logic signed [17:0] b);
    @(negedge clk); ce=enable; x=a; y=b;
    @(posedge clk);
    if (enable) begin
      stage1=stage0;
      stage0=48'($signed(a))*48'($signed(b));
    end
    #1;
    if(p !== stage1) $fatal(1,"APM pipeline/CE got=%h expected=%h",p,stage1);
    checks++;
  endtask
  initial begin
    repeat(2) @(negedge clk);
    rst=0;
    cycle(1,25'sd3,18'sd7);
    cycle(1,-25'sd4,18'sd9);
    cycle(1,25'sh0ffffff,-18'sd1);
    cycle(0,25'sd88,18'sd99);
    cycle(0,-25'sd1,-18'sd1);
    cycle(1,25'sh1000000,18'sh20000);
    cycle(1,-25'sd1,-18'sd1);
    cycle(1,0,18'sh1ffff);
    for(int n=0;n<200;n++) cycle(n%7!=0,25'($urandom),18'($urandom));
    cycle(1,0,0); cycle(1,0,0);
    if($test$plusargs("negative")) $fatal(1,"intentional checker negative");
    $display("V2_PASS checks=%0d",checks); $finish;
  end
  initial begin #20000; $fatal(1,"timeout"); end
endmodule
