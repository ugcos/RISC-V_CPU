`timescale 1ns/1ps
// Synchronous simple dual-port RAM, no array reset; reload inputs after reset.
module npu_bank_ram #(parameter WIDTH=8, parameter DEPTH=256) (
    input wire clk,
    input wire host_we, input wire [31:0] host_addr,
    input wire [WIDTH-1:0] host_wdata, output reg [WIDTH-1:0] host_rdata,
    input wire compute_en, input wire [31:0] compute_addr,
    output reg [WIDTH-1:0] compute_rdata
);
    localparam AW=(DEPTH<=1)?1:$clog2(DEPTH);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    always @(posedge clk) begin
        if (host_we && host_addr<DEPTH) mem[host_addr[AW-1:0]] <= host_wdata;
        host_rdata <= host_addr<DEPTH ? mem[host_addr[AW-1:0]] : {WIDTH{1'bx}};
        if (compute_en) compute_rdata <= compute_addr<DEPTH ? mem[compute_addr[AW-1:0]] : {WIDTH{1'bx}};
    end
endmodule
