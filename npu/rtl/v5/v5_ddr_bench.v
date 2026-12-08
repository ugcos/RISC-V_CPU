`timescale 1ns/1ps
// DDR bandwidth benchmark on the wide DMA (H-A). All sizes in 32-byte lines.
// mode 0 seq write, 1 seq read+verify, 2 strided write, 3 strided read+verify,
// 4 mixed (read+verify region A while writing region B, concurrently).
// Seq modes: one command of chunk_lines lines (count ignored).
// Strided: count commands of chunk lines, command k at base + k*stride bytes
// (models a concat channel-slice write: 64 B = 2 lines, 256 B = 8 lines).
// Data of every line is a function of its byte address and seed, so a read
// pass verifies an earlier write pass. cycles = start .. last B / last beat.
module v5_ddr_bench #(parameter LEN_W=24) (
    input wire clk, input wire rst_n,
    input wire start,
    input wire [2:0] mode,
    input wire [31:0] base_a, input wire [31:0] base_b,
    input wire [LEN_W-1:0] chunk_lines, input wire [31:0] stride_bytes,
    input wire [23:0] count,
    input wire [31:0] seed,
    output reg busy, output reg done,
    output reg [31:0] cycles, output reg [31:0] err_lines,
    output reg [31:0] rd_lines, output reg [31:0] wr_lines,
    // to the DMA
    output reg rd_cmd_valid, input wire rd_cmd_ready,
    output reg [31:0] rd_cmd_addr, output reg [LEN_W-1:0] rd_cmd_lines,
    input wire rd_valid, input wire [255:0] rd_data, output wire rd_ready,
    input wire rd_idle,
    output reg wr_cmd_valid, input wire wr_cmd_ready,
    output reg [31:0] wr_cmd_addr, output reg [LEN_W-1:0] wr_cmd_lines,
    output wire wr_valid, input wire wr_ready,
    output wire [255:0] wr_data, output wire [31:0] wr_strb,
    input wire wr_idle
);
    function [255:0] pattern;
        input [31:0] addr; input [31:0] s;
        integer i; reg [26:0] l;
        begin
            l=addr[31:5];
            for(i=0;i<8;i=i+1)
                pattern[i*32+:32]={l[23:0],i[2:0],5'd0}^s^{l[10:0],l[26:11],5'd0}^(32'h9e3779b9*i);
        end
    endfunction
    wire do_rd=(mode==1)||(mode==3)||(mode==4);
    wire do_wr=(mode==0)||(mode==2)||(mode==4);
    wire strided=(mode==2)||(mode==3);
    wire [31:0] wbase=(mode==4)?base_b:base_a;
    wire [23:0] ncmd=strided?count:24'd1;
    wire cfg_ok=(chunk_lines!=0)&&(ncmd!=0);
    reg [31:0] rc_addr, wc_addr;
    // command issue counters
    reg [23:0] rc_k, wc_k;
    // stream counters: line within chunk, chunk index, current address
    reg [LEN_W-1:0] rs_l, ws_l; reg [23:0] rs_k, ws_k;
    reg [31:0] rs_base, ws_base;
    wire [31:0] rs_addr=rs_base+{rs_l,5'd0};
    wire [31:0] ws_addr=ws_base+{ws_l,5'd0};
    reg rs_on, ws_on;
    assign rd_ready=busy&&rs_on;
    assign wr_valid=busy&&ws_on;
    assign wr_data=pattern(ws_addr,seed);
    assign wr_strb=32'hffffffff;
    wire rfire=rd_valid&&rd_ready;
    wire wfire=wr_valid&&wr_ready;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            busy<=0; done<=0; cycles<=0; err_lines<=0; rd_lines<=0; wr_lines<=0;
            rd_cmd_valid<=0; rd_cmd_addr<=0; rc_addr<=0; wc_addr<=0; rd_cmd_lines<=0;
            wr_cmd_valid<=0; wr_cmd_addr<=0; wr_cmd_lines<=0;
            rc_k<=0; wc_k<=0; rs_l<=0; ws_l<=0; rs_k<=0; ws_k<=0;
            rs_base<=0; ws_base<=0; rs_on<=0; ws_on<=0;
        end else if(start&&!busy) begin
            busy<=1; done<=0; cycles<=0; err_lines<=0; rd_lines<=0; wr_lines<=0;
            rc_k<=0; wc_k<=0; rs_l<=0; ws_l<=0; rs_k<=0; ws_k<=0;
            rs_base<=base_a; ws_base<=wbase; rc_addr<=base_a; wc_addr<=wbase;
            rs_on<=do_rd&&cfg_ok;
            ws_on<=do_wr&&cfg_ok;
        end else if(busy) begin
            cycles<=cycles+1'b1;
            // read commands
            if(rd_cmd_valid&&rd_cmd_ready) rd_cmd_valid<=0;
            else if(!rd_cmd_valid&&do_rd&&rc_k<ncmd&&cfg_ok) begin
                rd_cmd_valid<=1; rd_cmd_addr<=rc_addr; rd_cmd_lines<=chunk_lines;
                rc_addr<=rc_addr+stride_bytes; rc_k<=rc_k+1'b1;
            end
            if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
            else if(!wr_cmd_valid&&do_wr&&wc_k<ncmd&&cfg_ok) begin
                wr_cmd_valid<=1; wr_cmd_addr<=wc_addr; wr_cmd_lines<=chunk_lines;
                wc_addr<=wc_addr+stride_bytes; wc_k<=wc_k+1'b1;
            end
            // read stream verify
            if(rfire) begin
                rd_lines<=rd_lines+1'b1;
                if(rd_data!=pattern(rs_addr,seed)) err_lines<=err_lines+1'b1;
                if(rs_l==chunk_lines-1'b1) begin
                    rs_l<=0; rs_k<=rs_k+1'b1; rs_base<=rs_base+stride_bytes;
                    if(rs_k==ncmd-1'b1) rs_on<=0;
                end else rs_l<=rs_l+1'b1;
            end
            if(wfire) begin
                wr_lines<=wr_lines+1'b1;
                if(ws_l==chunk_lines-1'b1) begin
                    ws_l<=0; ws_k<=ws_k+1'b1; ws_base<=ws_base+stride_bytes;
                    if(ws_k==ncmd-1'b1) ws_on<=0;
                end else ws_l<=ws_l+1'b1;
            end
            if(!rs_on&&!ws_on&&!rd_cmd_valid&&!wr_cmd_valid&&rd_idle&&wr_idle
               &&(!do_rd||rc_k!=0||!cfg_ok)&&(!do_wr||wc_k!=0||!cfg_ok)) begin
                busy<=0; done<=1;
            end
        end
    end
endmodule
