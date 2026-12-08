`timescale 1ns/1ps
// First-word-fall-through FIFO on a simple dual-port RAM with registered read
// (maps to DRM). The RAM is never read at the address written in the same
// cycle: a read is issued only for an entry already committed (ram_cnt!=0),
// and wptr points to a free slot, so read/write-first behaviour is irrelevant.
// Two output registers (head + skid) sustain one word per cycle.
// count = all entries held (RAM + in-flight read + output registers).
module v5_fifo #(parameter W=256, parameter AW=6) (
    input wire clk, input wire rst_n,
    input wire push, input wire [W-1:0] din, output wire full,
    output wire valid, output wire [W-1:0] dout, input wire pop,
    output reg [AW:0] count
);
    localparam DEPTH=1<<AW;
    reg [W-1:0] mem [0:DEPTH-1];
    reg [AW-1:0] wptr, rptr;
    reg [AW:0] ram_cnt;
    reg [W-1:0] ram_q, o0, o1;
    reg v0, v1, pend;
    assign full=(count==DEPTH);
    assign valid=v0;
    assign dout=o0;
    wire do_pop=pop&&v0;
    wire do_push=push&&!full;
    // slots left in the output stage after this cycle's pop
    wire [1:0] held=v0+v1+pend-(do_pop?2'd1:2'd0);
    wire issue=(ram_cnt!=0)&&(held<2);
    always @(posedge clk) begin
        if(do_push) mem[wptr]<=din;
        if(issue) ram_q<=mem[rptr];
    end
`ifndef SYNTHESIS
    always @(posedge clk)
        if(do_push&&issue&&wptr==rptr) $fatal(1,"v5_fifo same-address read/write");
`endif
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            wptr<=0; rptr<=0; ram_cnt<=0; count<=0; v0<=0; v1<=0; pend<=0;
            o0<=0; o1<=0;
        end else begin
            if(do_push) wptr<=wptr+1'b1;
            if(issue) rptr<=rptr+1'b1;
            ram_cnt<=ram_cnt+(do_push?1'b1:1'b0)-(issue?1'b1:1'b0);
            count<=count+(do_push?1'b1:1'b0)-(do_pop?1'b1:1'b0);
            pend<=issue;
            // output stage: pop head, then shift skid, then land ram_q
            if(do_pop) begin
                if(v1) begin o0<=o1; v1<=0;
                    if(pend) begin o1<=ram_q; v1<=1; end
                end else if(pend) begin o0<=ram_q; end
                else v0<=0;
            end else begin
                if(pend) begin
                    if(!v0) begin o0<=ram_q; v0<=1; end
                    else begin o1<=ram_q; v1<=1; end
                end
            end
        end
    end
endmodule
