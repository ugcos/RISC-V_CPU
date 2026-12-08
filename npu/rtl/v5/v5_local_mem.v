`timescale 1ns/1ps
// V5 on-chip memory: four byte-addressed regions at 0x4_0000, 0x5_0000,
// 0x6_0000, 0x7_0000 (REGION_BYTES each, P_COLS=8 byte lanes).
// Lane g holds the bytes at addresses 32*w + 8*j + g (j=0..3) in 32-bit word w,
// so one 32-byte aligned line is one word in every lane.
// Ports:
//  - scheduler read: P_COLS-byte rotated word at any byte address, one clock
//    latency (same contract as v4_local_mem); regions 4, 5, 7.
//  - scheduler out: P_COLS strobed bytes at any alignment (output pipe); any region.
//  - DMA line write: 32-byte aligned line with 32 strobes; any region.
//  - DMA line read: 32-byte aligned line, one clock latency; region 6 only
//    (the scheduler never reads region 6, so its read ports are independent).
// Each lane RAM has one write and one read per clock. Ownership (engine):
// region 6 is written only by the out port, regions 4/5/7 only by the DMA
// write port; same-word read/write never happens (ping-pong), asserted in sim.
module v5_local_mem #(parameter P_COLS=8, parameter REGION_BYTES=65536,
    // region 3 (0x7_0000) only holds the {bias,mult} table: smaller, placed close
    parameter REGION3_BYTES=65536) (
    input wire clk,
    input wire rd_en, input wire [31:0] rd_addr,
    output reg [7:0] rd_data, output reg [P_COLS*8-1:0] rd_word_data,
    input wire out_valid, output wire out_ready,
    input wire [31:0] out_addr, input wire [P_COLS*8-1:0] out_data, input wire [P_COLS-1:0] out_strb,
    input wire lw_en, input wire [31:0] lw_addr, input wire [255:0] lw_data, input wire [31:0] lw_strb,
    input wire lr_en, input wire [31:0] lr_addr, output wire [255:0] lr_data
);
    localparam WORDS=REGION_BYTES/32;
    localparam AW=$clog2(WORDS);
    localparam OW=$clog2(REGION_BYTES);
    assign out_ready=1'b1;
    function [1:0] rsel; input [31:0] a; begin rsel=a[17:16]; end endfunction
    function inwin; input [31:0] a; begin
        inwin=(a[31:18]==14'd1)&&({16'd0,a[15:0]}<((a[17:16]==2'd3)?REGION3_BYTES:REGION_BYTES)); end endfunction
    wire [OW-1:0] rd_off=rd_addr[OW-1:0];
    reg [1:0] rd_reg_q; reg rd_hit_q; reg [2:0] rd_lane_q;
    reg [1:0] rd_j_q [0:P_COLS-1];
    wire [31:0] q [0:3][0:P_COLS-1];
    genvar r, g;
    generate for(r=0;r<4;r=r+1) begin: region
        for(g=0;g<P_COLS;g=g+1) begin: lane
            localparam RW=(r==3)?REGION3_BYTES/32:WORDS;
            localparam RAW=$clog2(RW);
            reg [31:0] mem[0:RW-1];
            reg [31:0] rq;
            // scheduler rotated read: lane g holds byte rd_off + ((g - rd_off) mod 8)
            wire [2:0] rshift=(g+P_COLS-rd_off%P_COLS)%P_COLS;
            wire [OW:0] rbyte={1'b0,rd_off}+rshift;
            wire [AW-1:0] sra=rbyte[OW-1:5];
            // out port: lane g takes byte (g - out_addr) mod 8 of the word
            wire [2:0] olane=(g+P_COLS-out_addr%P_COLS)%P_COLS;
            wire [OW:0] obyte={1'b0,out_addr[OW-1:0]}+olane;
`ifdef V5_LEAN
            // V5_LEAN: ownership is structural, region 6 (r=2) out port only, regions 4/5/7 DMA only
            wire o_we=(r==2) && out_valid && inwin(out_addr) && rsel(out_addr)==r && out_strb[olane];
            wire l_we=(r!=2) && lw_en && inwin(lw_addr) && rsel(lw_addr)==r &&
                      (lw_strb[g]|lw_strb[8+g]|lw_strb[16+g]|lw_strb[24+g]);
`ifndef SYNTHESIS
            always @(posedge clk) begin
                if(r!=2 && out_valid && inwin(out_addr) && rsel(out_addr)==r && out_strb[olane])
                    $fatal(1,"v5_local_mem: V5_LEAN out-port write to region %0d", r);
                if(r==2 && lw_en && inwin(lw_addr) && rsel(lw_addr)==r && (lw_strb[g]|lw_strb[8+g]|lw_strb[16+g]|lw_strb[24+g]))
                    $fatal(1,"v5_local_mem: V5_LEAN DMA write to region 6");
            end
`endif
`else
            wire o_we=out_valid && inwin(out_addr) && rsel(out_addr)==r && out_strb[olane];
            wire l_we=lw_en && inwin(lw_addr) && rsel(lw_addr)==r &&
                      (lw_strb[g]|lw_strb[8+g]|lw_strb[16+g]|lw_strb[24+g]);
`endif
            wire [AW-1:0] wa=o_we ? obyte[OW-1:5] : lw_addr[OW-1:5];
            wire [3:0] be=o_we ? (4'b0001<<obyte[4:3]) : {lw_strb[24+g],lw_strb[16+g],lw_strb[8+g],lw_strb[g]};
            wire [31:0] wd=o_we ? {4{out_data[olane*8+:8]}} :
                                  {lw_data[(24+g)*8+:8],lw_data[(16+g)*8+:8],lw_data[(8+g)*8+:8],lw_data[g*8+:8]};
            wire sch_rd=rd_en && inwin(rd_addr) && rsel(rd_addr)==r && r!=2;
            wire dma_rd=lr_en && r==2;
            wire [AW-1:0] ra=dma_rd ? lr_addr[OW-1:5] : sra;
            always @(posedge clk) begin
                if((o_we||l_we)&&be[0]) mem[wa[RAW-1:0]][7:0]<=wd[7:0];
                if((o_we||l_we)&&be[1]) mem[wa[RAW-1:0]][15:8]<=wd[15:8];
                if((o_we||l_we)&&be[2]) mem[wa[RAW-1:0]][23:16]<=wd[23:16];
                if((o_we||l_we)&&be[3]) mem[wa[RAW-1:0]][31:24]<=wd[31:24];
                if(sch_rd||dma_rd) rq<=mem[ra[RAW-1:0]];
            end
            assign q[r][g]=rq;
`ifndef SYNTHESIS
            always @(posedge clk) begin
                if(o_we && l_we) $fatal(1,"v5_local_mem: write port collision region=%0d lane=%0d",r,g);
                if((o_we||l_we) && (sch_rd||dma_rd) && wa==ra) $fatal(1,"v5_local_mem: same-word read/write region=%0d lane=%0d",r,g);
                if(r==2 && lr_en && rd_en && inwin(rd_addr) && rsel(rd_addr)==2) $fatal(1,"v5_local_mem: scheduler read of region 6");
            end
`endif
        end
    end endgenerate
    integer i;
    always @(posedge clk) if(rd_en) begin
        rd_reg_q<=rsel(rd_addr);
        rd_hit_q<=inwin(rd_addr) && rsel(rd_addr)!=2;
        rd_lane_q<=rd_off%P_COLS;
        for(i=0;i<P_COLS;i=i+1) rd_j_q[i]<=(({1'b0,rd_off}+((i+P_COLS-rd_off%P_COLS)%P_COLS))>>3)&3;
    end
    reg [31:0] wsel; reg [7:0] bsel;
    always @* begin
        for(i=0;i<P_COLS;i=i+1) begin
            wsel=(rd_reg_q==2'd3)?q[3][(rd_lane_q+i)%P_COLS]:(rd_reg_q[0]?q[1][(rd_lane_q+i)%P_COLS]:q[0][(rd_lane_q+i)%P_COLS]);
            bsel=wsel[rd_j_q[(rd_lane_q+i)%P_COLS]*8+:8];
            rd_word_data[i*8+:8]=rd_hit_q ? bsel : 8'd0;
        end
`ifdef V5_LEAN
        rd_data=8'd0;                                   // V5_LEAN: the byte read port is unused in V5
`else
        wsel=(rd_reg_q==2'd3)?q[3][rd_lane_q]:(rd_reg_q[0]?q[1][rd_lane_q]:q[0][rd_lane_q]);
        rd_data=rd_hit_q ? wsel[rd_j_q[rd_lane_q]*8+:8] : 8'd0;
`endif
    end
    genvar k;
    generate for(k=0;k<32;k=k+1) begin: lr
        assign lr_data[k*8+:8]=q[2][k%8][(k/8)*8+:8];
    end endgenerate
endmodule
