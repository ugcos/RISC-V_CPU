`timescale 1ns/1ps
// C row read (one synchronous clock) -> P_COLS requant lanes -> row FIFO.
// Every issued read reserves a FIFO slot until the word is accepted by FM.
// Thus stopping the sink can never overwrite an in-flight row or drop data.
module v32_output_pipe #(
    parameter P_COLS=4, MAX_ROWS=16, MAX_COLS=16,
    parameter ACC_W=32, BYTE_W=8, ADDR_W=32, MULT_W=20,
    parameter FIFO_DEPTH=8,
    // V4: per-row bias (bias_row) and a lane-wise 256-entry INT8 LUT applied
    // to the saturated requant output (lut_en). 0 = V3.3 circuit unchanged.
    parameter ENABLE_V4=0,
    // V4.1 H2: residual fusion. For a fused tile every word is written twice:
    // first the GEMM tensor byte q (requant saturated, after the optional LUT),
    // then sat8(q + r): r is read at (word address + res_src) and the fused byte
    // is written at (word address + res_dst); res_src/res_dst are byte offsets
    // from the GEMM C tensor (the pipe base is only the current tile's corner).
    // Two saturations, in the golden order. 0 = unchanged.
    parameter ENABLE_RESID_FUSE=0,
    // V5: per-column multiplier (pc_mult selects mults[col] instead of mult)
    // and a writable LUT RAM per lane: two 256-entry tables per lane, table
    // ((col/P_COLS)%2) is used for column col, so a 16-column tile can carry
    // 16 per-channel tables; shared tables are written to every lane/table.
    // 0 = circuit unchanged.
    parameter ENABLE_V5=0
)(
    input wire clk,rst_n,clear,start,
    input wire [ADDR_W-1:0] rows,cols,base,stride,
    input wire [MAX_COLS*ACC_W-1:0] biases,
    input wire [MAX_COLS*ACC_W-1:0] mults,
    input wire pc_mult,
    input wire lut_we, input wire [8:0] lut_addr, input wire [P_COLS-1:0] lut_lane_mask, input wire [7:0] lut_wdata,
    input wire [ACC_W-1:0] mult,
    input wire [4:0] shift,input wire relu,
    input wire bias_row,lut_en,
    output reg busy,done,
    output wire [ADDR_W-1:0] c_read_row_index,c_read_col_base,
    input wire [P_COLS*ACC_W-1:0] c_row_data,
    output wire out_valid,input wire out_ready,
    output wire [ADDR_W-1:0] out_addr,
    output wire [P_COLS*BYTE_W-1:0] out_data,
    output wire [P_COLS-1:0] out_strb,
    output reg [ADDR_W-1:0] wait_cycles,
    input wire res_en,
    input wire [ADDR_W-1:0] res_src, res_dst,
    output wire res_rd_en, output wire [ADDR_W-1:0] res_rd_addr,
    input wire [P_COLS*BYTE_W-1:0] res_rd_word
);
    localparam PTR_W=(FIFO_DEPTH<=1)?1:$clog2(FIFO_DEPTH);
    localparam COUNT_W=$clog2(FIFO_DEPTH+1);
    localparam Q_LATENCY=4;
    reg [ADDR_W-1:0] req_row,req_col,word_addr,row_addr;
    reg [ADDR_W-1:0] nrows,ncols,row_stride;
    reg [MAX_COLS*ACC_W-1:0] bias_q;
    reg [ACC_W-1:0] mult_q;
    reg [4:0] shift_q;
    reg relu_q,requests_done,read_pending,read_last;
    reg bias_row_q,lut_q;
    reg [ADDR_W-1:0] read_addr;
    reg [P_COLS*ACC_W-1:0] read_bias;
    reg [MAX_COLS*ACC_W-1:0] mults_q;
    reg pcm_q;
    reg [P_COLS*ACC_W-1:0] read_mult;
    reg read_grp;
    reg [Q_LATENCY-1:0] tag_grp;
    reg [P_COLS-1:0] read_strb;
    reg [ADDR_W-1:0] tag_addr[0:Q_LATENCY-1];
    reg [P_COLS-1:0] tag_strb[0:Q_LATENCY-1];
    reg [Q_LATENCY-1:0] tag_last;
    reg [PTR_W-1:0] wr_ptr,rd_ptr;
    reg [COUNT_W-1:0] fifo_count,reserved;
    reg [ADDR_W-1:0] fifo_addr[0:FIFO_DEPTH-1];
    reg [P_COLS*BYTE_W-1:0] fifo_data[0:FIFO_DEPTH-1];
    reg [P_COLS-1:0] fifo_strb[0:FIFO_DEPTH-1];
    reg fifo_last[0:FIFO_DEPTH-1];
    // H2 state: operand words follow the C read by one clock, then ride the
    // same delay line as tag_addr; FIFO entries keep the fused word too.
    reg fuse_q, second_q;
    reg [ADDR_W-1:0] res_src_q, res_dst_q;
    reg [P_COLS*BYTE_W-1:0] tag_res[0:Q_LATENCY-1];
    reg [P_COLS*BYTE_W-1:0] fifo_fused[0:FIFO_DEPTH-1];
    wire fusing=ENABLE_RESID_FUSE && fuse_q;
    wire issue=busy && !requests_done && reserved<FIFO_DEPTH && !clear;
    wire [P_COLS-1:0] qvalid;
    wire [P_COLS*BYTE_W-1:0] qdata;
    wire push=busy && qvalid[0] && !clear;
    wire accept=out_valid && out_ready;
    // A fused entry leaves the FIFO only after its second (fused) write.
    wire pop=accept && (!fusing || second_q);
    wire last_request=(req_row+1==nrows) && (req_col+P_COLS>=ncols);
    assign c_read_row_index=req_row;
    assign c_read_col_base=req_col;
    assign out_valid=busy && fifo_count!=0 && !clear;
    assign out_addr=(fusing && second_q) ? fifo_addr[rd_ptr]+res_dst_q : fifo_addr[rd_ptr];
    assign out_data=(fusing && second_q) ? fifo_fused[rd_ptr] : fifo_data[rd_ptr];
    assign res_rd_en=ENABLE_RESID_FUSE && fuse_q && issue;
    assign res_rd_addr=word_addr+res_src_q;
    assign out_strb=fifo_strb[rd_ptr];
    wire [P_COLS*BYTE_W-1:0] lut_data;
    genvar lane;
    localparam LGP=(P_COLS<2)?1:$clog2(P_COLS);
    generate if(ENABLE_V5) begin: out_lut_ram
        for(lane=0;lane<P_COLS;lane=lane+1)begin: lut_lane
            // Address {table, q+128}; asynchronous read (distributed RAM).
            // Written only between tasks (the engine loads tables before START).
            reg [7:0] lmem[0:511];
            always @(posedge clk) if(lut_we && lut_lane_mask[lane]) lmem[lut_addr]<=lut_wdata;
            assign lut_data[lane*BYTE_W+:BYTE_W]=lmem[{tag_grp[Q_LATENCY-1],~qdata[lane*BYTE_W+BYTE_W-1],qdata[lane*BYTE_W+:BYTE_W-1]}];
        end
    end else if(ENABLE_V4) begin: out_lut
        for(lane=0;lane<P_COLS;lane=lane+1)begin: lut_lane
            // Address = q+128 (sign bit inverted); generated case ROM per lane.
            v4_act_rom rom(.a({~qdata[lane*BYTE_W+BYTE_W-1],qdata[lane*BYTE_W+:BYTE_W-1]}),.q(lut_data[lane*BYTE_W+:BYTE_W]));
        end
    end else begin: no_lut
        assign lut_data=qdata;
    end endgenerate
    generate for(lane=0;lane<P_COLS;lane=lane+1)begin: requant_lane
        // Bias selection runs beside the synchronous C read.  Registering
        // it here keeps the enlarged tile's mux out of the requant adder
        // path without adding a clock to the S1-compatible read cadence.
        wire [ACC_W-1:0] lane_bias=read_bias[lane*ACC_W+:ACC_W];
        v32_requant #(.ACC_W(ACC_W),.MULT_W(MULT_W),.QUANT_W(BYTE_W)) quantizer(
            .clk(clk),.rst_n(rst_n),.clear(clear),.in_valid(read_pending && busy),
            .acc(c_row_data[lane*ACC_W+:ACC_W]),.bias(lane_bias),.mult((ENABLE_V5 && pcm_q)?read_mult[lane*ACC_W+:ACC_W]:mult_q),
            .shift(shift_q),.relu(relu_q),.out_valid(qvalid[lane]),
            .quantized(qdata[lane*BYTE_W+:BYTE_W]),.raw());
    end endgenerate
    // sat8(q + r) per lane on the final GEMM byte.
    wire [P_COLS*BYTE_W-1:0] push_q=((ENABLE_V4 || ENABLE_V5) && lut_q)?lut_data:qdata;
    reg [P_COLS*BYTE_W-1:0] fused_word;
    reg signed [BYTE_W:0] fsum;
    integer fl;
    always @* begin
        for(fl=0;fl<P_COLS;fl=fl+1)begin
            fsum=$signed(push_q[fl*BYTE_W+:BYTE_W])+$signed(tag_res[Q_LATENCY-1][fl*BYTE_W+:BYTE_W]);
            fused_word[fl*BYTE_W+:BYTE_W]=(fsum>127)?8'h7f:(fsum< -128)?8'h80:fsum[BYTE_W-1:0];
        end
    end
    // Operand delay line: plain pipeline registers (no reset/clear needed, a
    // value is only consumed together with its own tag_addr at push).
    integer jr;
    always @(posedge clk) if(ENABLE_RESID_FUSE) begin
        tag_res[0]<=res_rd_word;
        for(jr=1;jr<Q_LATENCY;jr=jr+1) tag_res[jr]<=tag_res[jr-1];
    end
    integer j;
    always @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            busy<=0;done<=0;wait_cycles<=0;
            req_row<=0;req_col<=0;word_addr<=0;row_addr<=0;
            nrows<=0;ncols<=0;row_stride<=0;bias_q<=0;mult_q<=0;shift_q<=0;relu_q<=0;bias_row_q<=0;lut_q<=0;
            requests_done<=0;read_pending<=0;read_last<=0;read_addr<=0;read_bias<=0;read_strb<=0;
            tag_last<=0;wr_ptr<=0;rd_ptr<=0;fifo_count<=0;reserved<=0;
            for(j=0;j<Q_LATENCY;j=j+1)begin tag_addr[j]<=0;tag_strb[j]<=0;end
            fuse_q<=0;second_q<=0;res_src_q<=0;res_dst_q<=0;
            mults_q<=0;pcm_q<=0;read_mult<=0;read_grp<=0;tag_grp<=0;
        end else if(clear)begin
            busy<=0;done<=0;requests_done<=0;read_pending<=0;second_q<=0;
            tag_last<=0;wr_ptr<=0;rd_ptr<=0;fifo_count<=0;reserved<=0;wait_cycles<=0;
        end else begin
            done<=0;
            read_pending<=issue;
            tag_last<={tag_last[Q_LATENCY-2:0],read_last};
            tag_addr[0]<=read_addr;tag_strb[0]<=read_strb;
            if(ENABLE_V5) tag_grp<={tag_grp[Q_LATENCY-2:0],read_grp};
            for(j=1;j<Q_LATENCY;j=j+1)begin
                tag_addr[j]<=tag_addr[j-1];tag_strb[j]<=tag_strb[j-1];
            end
            if(start && !busy)begin
                busy<=1;requests_done<=0;req_row<=0;req_col<=0;
                nrows<=rows;ncols<=cols;row_stride<=stride;
                word_addr<=base;row_addr<=base;bias_q<=biases;mult_q<=mult;shift_q<=shift;relu_q<=relu;
                bias_row_q<=ENABLE_V4 && bias_row;lut_q<=(ENABLE_V4 || ENABLE_V5) && lut_en;
                if(ENABLE_V5) begin mults_q<=mults; pcm_q<=pc_mult; end
                fuse_q<=ENABLE_RESID_FUSE && res_en;res_src_q<=res_src;res_dst_q<=res_dst;second_q<=0;
                wr_ptr<=0;rd_ptr<=0;fifo_count<=0;reserved<=0;wait_cycles<=0;
            end else if(busy)begin
                if((!requests_done && reserved==FIFO_DEPTH) || (out_valid && !out_ready))
                    wait_cycles<=wait_cycles+1'b1;
                if(issue)begin
                    read_addr<=word_addr;read_last<=last_request;
                    if(ENABLE_V5) read_grp<=req_col[LGP];
                    for(j=0;j<P_COLS;j=j+1)begin
                        read_strb[j]<=req_col+j<ncols;
                        if(ENABLE_V4 && bias_row_q)
                            read_bias[j*ACC_W+:ACC_W]<=(req_row<MAX_COLS) ? bias_q[req_row*ACC_W+:ACC_W] : {ACC_W{1'b0}};
                        else
`ifdef MUT_BIAS_COL
                        // mutation (sim only): bias of the neighbouring channel
                        read_bias[j*ACC_W+:ACC_W]<=(req_col+j+1<MAX_COLS) ?
                            bias_q[(req_col+j+1)*ACC_W+:ACC_W] : bias_q[(req_col+j)*ACC_W+:ACC_W];
`else
                        read_bias[j*ACC_W+:ACC_W]<=(req_col+j<MAX_COLS) ?
                            bias_q[(req_col+j)*ACC_W+:ACC_W] : {ACC_W{1'b0}};
`endif
`ifdef MUT_MULT_SHIFT
                        // mutation (sim only): multiplier of the neighbouring channel
                        if(ENABLE_V5) read_mult[j*ACC_W+:ACC_W]<=(req_col+j+1<MAX_COLS) ?
                            mults_q[(req_col+j+1)*ACC_W+:ACC_W] : mults_q[(req_col+j)*ACC_W+:ACC_W];
`else
                        if(ENABLE_V5) read_mult[j*ACC_W+:ACC_W]<=(req_col+j<MAX_COLS) ?
                            mults_q[(req_col+j)*ACC_W+:ACC_W] : {ACC_W{1'b0}};
`endif
                    end
                    if(last_request)requests_done<=1;
                    else if(req_col+P_COLS<ncols)begin
                        req_col<=req_col+P_COLS;word_addr<=word_addr+P_COLS;
                    end else begin
                        req_col<=0;req_row<=req_row+1'b1;
                        row_addr<=row_addr+row_stride;word_addr<=row_addr+row_stride;
                    end
                end
                case({issue,pop})
                    2'b10:reserved<=reserved+1'b1;
                    2'b01:reserved<=reserved-1'b1;
                    default:;
                endcase
                case({push,pop})
                    2'b10:fifo_count<=fifo_count+1'b1;
                    2'b01:fifo_count<=fifo_count-1'b1;
                    default:;
                endcase
                if(push)begin
                    fifo_addr[wr_ptr]<=tag_addr[Q_LATENCY-1];
                    fifo_data[wr_ptr]<=push_q;fifo_strb[wr_ptr]<=tag_strb[Q_LATENCY-1];
                    if(ENABLE_RESID_FUSE)fifo_fused[wr_ptr]<=fused_word;
                    fifo_last[wr_ptr]<=tag_last[Q_LATENCY-1];
                    wr_ptr<=(wr_ptr==FIFO_DEPTH-1)?{PTR_W{1'b0}}:wr_ptr+1'b1;
                end
                if(fusing && accept)second_q<=!second_q;
                if(pop)begin
                    rd_ptr<=(rd_ptr==FIFO_DEPTH-1)?{PTR_W{1'b0}}:rd_ptr+1'b1;
                    if(fifo_last[rd_ptr])begin busy<=0;done<=1;end
                end
            end
        end
    end
`ifndef SYNTHESIS
    initial begin
        if(P_COLS<1 || MAX_COLS<P_COLS || FIFO_DEPTH<2 || ACC_W!=32 || BYTE_W!=8)
            $fatal(1,"OUTPUT illegal parameters");
    end
    always @(posedge clk)if(rst_n && !clear)begin
        if(start && !busy && (rows==0 || cols==0 || rows>MAX_ROWS || cols>MAX_COLS))
            $fatal(1,"OUTPUT invalid tile shape");
        if(busy && ((reserved>FIFO_DEPTH) || (fifo_count>reserved) ||
           (push && fifo_count==FIFO_DEPTH && !pop)))$fatal(1,"OUTPUT FIFO overflow");
        if(busy && qvalid!={P_COLS{qvalid[0]}})$fatal(1,"OUTPUT requant lane valid mismatch");
        if(done && (reserved!=0 || fifo_count!=0 || read_pending || |qvalid))
            $fatal(1,"OUTPUT premature done before pipeline drained");
    end
`endif
endmodule
