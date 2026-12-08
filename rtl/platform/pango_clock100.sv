// Local MES2L676-100HP board clock adapter, 27MHz input -> 100MHz nominal.
// UG041001 V1.8 2.6.1: VCO=27*37.5*1/1=1012.5MHz, OUT0=VCO/10.125.
// Divider candidate independently checked with installed createDivideParam.tcl.
// Lock/frequency simulation is not a physical jitter or board measurement.
module pango_clock100 (
  input wire clk_i, rst_i,
  output wire clk_o, locked_o
);
  GTP_GPLL #(.CLKIN_FREQ(27.0),.STATIC_RATIOI(1),.STATIC_RATIOM(1),
    .STATIC_RATIO0(10.125),.STATIC_RATIOF(37.5),.STATIC_DUTY0(10),.STATIC_DUTYF(37),
    .INTERNAL_FB("CLKOUTF"),.EXTERNAL_FB("DISABLE"),.LOCK_MODE(1'b0)) u_pll(
    .CLKIN1(clk_i),.CLKIN2(1'b0),.CLKIN_SEL(1'b0),.CLKFB(1'b0),
    .CLKOUT0(clk_o),.CLKOUT0N(),.CLKOUT1(),.CLKOUT1N(),.CLKOUT2(),.CLKOUT2N(),
    .CLKOUT3(),.CLKOUT3N(),.CLKOUT4(),.CLKOUT5(),.CLKOUT6(),.CLKOUTF(),.CLKOUTFN(),
    .LOCK(locked_o),.RST(rst_i),.PLL_PWD(1'b0),
    .DPS_CLK(1'b0),.DPS_EN(1'b0),.DPS_DIR(1'b0),.DPS_DONE(),
    .CLKOUT0_SYN(1'b0),.CLKOUT1_SYN(1'b0),.CLKOUT2_SYN(1'b0),.CLKOUT3_SYN(1'b0),
    .CLKOUT4_SYN(1'b0),.CLKOUT5_SYN(1'b0),.CLKOUT6_SYN(1'b0),.CLKOUTF_SYN(1'b0),
    .APB_CLK(1'b0),.APB_RST_N(1'b0),.APB_ADDR(5'b0),.APB_SEL(1'b0),
    .APB_EN(1'b0),.APB_WRITE(1'b0),.APB_WDATA(16'b0),.APB_RDATA(),.APB_READY());
endmodule
