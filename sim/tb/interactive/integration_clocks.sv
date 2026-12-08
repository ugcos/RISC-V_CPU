// Simulation-only clocks for the delayed-memory benchmark. Physical clock/PLL
// verification uses the separate unmodified Vendor integration test.
`timescale 1ns/1ps
module pango_clock100(input wire clk_i,rst_i,output wire clk_o,locked_o);
    logic c=0; always #5 c=~c; assign clk_o=c;
    assign locked_o=!rst_i;
endmodule
module ui_clock #(parameter integer Pixel=0)(input wire clk_i,rst_i,output wire clk_o,locked_o);
    assign clk_o=clk_i;
    assign locked_o=!rst_i;
endmodule
