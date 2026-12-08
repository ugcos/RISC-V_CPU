`timescale 1ns/1ps
// One registered hop per enabled clock. Accumulation wraps modulo 2**32.
module pe_int8 (
    input wire clk, input wire rst_n, input wire clear, input wire enable,
    input wire signed [7:0] a_in, input wire signed [7:0] b_in,
    input wire a_valid, input wire b_valid,
    output reg signed [7:0] a_out, output reg signed [7:0] b_out,
    output reg a_out_valid, output reg b_out_valid,
    output reg signed [31:0] accumulator
);
    wire signed [15:0] product = a_in * b_in;
    wire signed [31:0] extended_product = {{16{product[15]}}, product};
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_out <= 0; b_out <= 0; a_out_valid <= 0; b_out_valid <= 0;
            accumulator <= 0;
        end else if (clear) begin
            a_out <= 0; b_out <= 0; a_out_valid <= 0; b_out_valid <= 0;
            accumulator <= 0;
        end else if (enable) begin
            a_out <= a_in; b_out <= b_in;
            a_out_valid <= a_valid; b_out_valid <= b_valid;
            if (a_valid && b_valid) accumulator <= accumulator + extended_product;
        end
    end
endmodule
