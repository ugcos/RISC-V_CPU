`timescale 1ns/1ps
module systolic_array #(parameter P = 4) (
    input wire clk, input wire rst_n, input wire clear, input wire enable,
    input wire [P*8-1:0] a_left, input wire [P*8-1:0] b_top,
    input wire [P-1:0] a_valid, input wire [P-1:0] b_valid,
    output wire [P*P*32-1:0] sums
);
    wire [7:0] a_link [0:P*P-1];
    wire [7:0] b_link [0:P*P-1];
    wire av_link [0:P*P-1];
    wire bv_link [0:P*P-1];
    genvar r,c;
    generate for (r=0;r<P;r=r+1) begin: rows
        for (c=0;c<P;c=c+1) begin: cols
            wire [7:0] ai, bi;
            wire av, bv;
            if (c==0) begin: left_edge
                assign ai = a_left[r*8+:8]; assign av = a_valid[r];
            end else begin: from_west
                assign ai = a_link[r*P+c-1]; assign av = av_link[r*P+c-1];
            end
            if (r==0) begin: top_edge
                assign bi = b_top[c*8+:8]; assign bv = b_valid[c];
            end else begin: from_north
                assign bi = b_link[(r-1)*P+c]; assign bv = bv_link[(r-1)*P+c];
            end
            pe_int8 pe (.clk(clk),.rst_n(rst_n),.clear(clear),.enable(enable),
                .a_in(ai),.b_in(bi),.a_valid(av),.b_valid(bv),
                .a_out(a_link[r*P+c]),.b_out(b_link[r*P+c]),
                .a_out_valid(av_link[r*P+c]),.b_out_valid(bv_link[r*P+c]),
                .accumulator(sums[(r*P+c)*32+:32]));
        end
    end endgenerate
endmodule
