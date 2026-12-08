`timescale 1ns/1ps
// Dual-clock FIFO, 2^AW words of W bits, Gray-code pointers through two-flop synchronizers.
// Write side keeps a private pointer (wtmp), a committed one (wcom) and a published one (wpub): only
// committed words become visible to the reader. commit marks everything written so far (including a
// write in the same cycle) as committed; abort drops the uncommitted words. The published pointer then
// walks to wcom one step per write clock, so its Gray code changes by exactly one bit per clock (a
// multi-word jump would not cross a two-flop synchronizer safely). COMMIT=0: every write is committed.
// Read side is first-word-fall-through with one output register (memory read is synchronous, so a
// DRM can be inferred); rlevel = words visible to the reader (including the output register).
// full is conservative (against the synchronized read pointer).
module v5_async_fifo #(parameter W=8, parameter AW=13, parameter COMMIT=1) (
    input wire wclk, input wire wrst_n,
    input wire we, input wire [W-1:0] wd, input wire commit, input wire abort, output wire full,
    input wire rclk, input wire rrst_n,
    input wire re, output reg [W-1:0] rd, output wire valid, output wire [AW:0] rlevel
);
    reg [W-1:0] mem [0:(1<<AW)-1];
    function [AW:0] b2g; input [AW:0] b; b2g=b^(b>>1); endfunction
    function [AW:0] g2b; input [AW:0] g; integer i; begin
        g2b[AW]=g[AW]; for(i=AW-1;i>=0;i=i-1) g2b[i]=g2b[i+1]^g[i]; end endfunction
    reg [AW:0] rptr, rptr_g;                                    // read side, declared before use
    // ---------------- write side ----------------
    reg [AW:0] wtmp, wcom, wpub, wpub_g;
    (* syn_preserve=1 *) reg [AW:0] rg_s1, rg_s2;
    wire [AW:0] rbin_w=g2b(rg_s2);
    assign full=(wtmp-rbin_w)==(1<<AW);
    wire wdo=we&&!full;
    wire [AW:0] wnext=wtmp+(wdo?1'b1:1'b0);
    always @(posedge wclk) if(wdo) mem[wtmp[AW-1:0]]<=wd;
    always @(posedge wclk or negedge wrst_n) begin
        if(!wrst_n) begin wtmp<=0; wcom<=0; wpub<=0; wpub_g<=0; rg_s1<=0; rg_s2<=0; end
        else begin
            rg_s1<=rptr_g; rg_s2<=rg_s1;
            if(COMMIT && abort) wtmp<=wcom;
            else begin
                wtmp<=wnext;
                if(!COMMIT || commit) wcom<=wnext;
            end
            if(wpub!=wcom) begin wpub<=wpub+1'b1; wpub_g<=b2g(wpub+1'b1); end
        end
    end
    // ---------------- read side ----------------
    (* syn_preserve=1 *) reg [AW:0] wg_s1, wg_s2;
    wire [AW:0] wbin_r=g2b(wg_s2);
    wire avail=(wbin_r!=rptr);
    reg ov;
    assign valid=ov;
    assign rlevel=(wbin_r-rptr)+(ov?1'b1:1'b0);
    wire load=avail&&(!ov||re);
    always @(posedge rclk) if(load) rd<=mem[rptr[AW-1:0]];
    always @(posedge rclk or negedge rrst_n) begin
        if(!rrst_n) begin rptr<=0; rptr_g<=0; ov<=0; wg_s1<=0; wg_s2<=0; end
        else begin
            wg_s1<=wpub_g; wg_s2<=wg_s1;
            if(load) begin rptr<=rptr+1'b1; rptr_g<=b2g(rptr+1'b1); ov<=1; end
            else if(re) ov<=0;
        end
    end
endmodule
