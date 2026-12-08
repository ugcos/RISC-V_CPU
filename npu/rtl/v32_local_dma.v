`timescale 1ns/1ps
// V3.1 on-chip "DMA": same command/stream contract as axi_dma (one command at
// a time, done pulses in the first idle cycle, abort -> error 4), but served
// from the local SRAM in a single cycle per byte instead of a DDR round trip.
//
// cmd_im2col=1 streams one complete A row (cmd_bytes elements starting at
// K index cmd_k) of the NHWC im2col matrix for output pixel cmd_row:
//   k = ((ky*kernel + kx) * Cin + c), padding positions stream 0.
// Output-pixel coordinates are tracked incrementally (row r after row r-1);
// any other row falls back to repeated subtraction, so order is not required.
module v32_local_dma #(
    parameter P_BYTES=4, ENABLE_TILE_READ=0,MAX_ROWS=16,MAX_ROW_BYTES=256,
    // W3: C=1 im2col emits one kernel-row run (<=P pixels) per beat.
    parameter ENABLE_WIDE_A_L0=0,
    // V4.1 H2: issue_hold=1 lends the local-memory read port to another reader
    // for that clock (no read is issued; nothing else changes). 0 = unchanged.
    parameter ENABLE_ISSUE_HOLD=0,
    // V5: im2col pixel stride independent of the channel count (8-channel
    // depthwise groups inside a C-channel buffer), vertical padding separate
    // from horizontal padding (row bands carry their own halo rows), and a
    // configurable padding byte. 0 = circuit unchanged.
    parameter ENABLE_V5=0
)(
    input wire clk,rst_n,
    input wire cmd_valid,
    output wire cmd_ready,
    input wire cmd_write,cmd_wide,
    input wire [31:0] cmd_addr,cmd_bytes,
    input wire cmd_im2col,
    // Tile read emits rows*row_bytes bytes; source rows may have a stride.
    // Disabled commands preserve the original one-row handshake and cycles.
    input wire cmd_tile_read,
    input wire [31:0] cmd_rows,cmd_row_bytes,cmd_src_stride,
    input wire [15:0] cmd_row,cmd_k,
    input wire [7:0] height,width,channels,out_width,
    input wire [1:0] kernel,stride,pad,
    input wire [15:0] v5_pstride, input wire [1:0] v5_pad_y, input wire [7:0] v5_pad_value,
    input wire abort,
    input wire issue_hold,
    output wire busy,
    output reg done,
    output reg [3:0] error,
    output wire m_valid,
    input wire m_ready,
    output wire [7:0] m_data,
    output wire [P_BYTES*8-1:0] m_word,output wire [31:0] m_count,
    output wire m_last,
    input wire s_valid,
    output wire s_ready,
    input wire [7:0] s_data,
    input wire s_last,
    output wire [31:0] lm_rd_addr,
    output wire lm_rd_en,
    input wire [7:0] lm_rd_data,input wire [P_BYTES*8-1:0] lm_rd_word,
    output wire [31:0] lm_wr_addr,
    output wire lm_wr_en,
    output wire [7:0] lm_wr_data
);
    localparam IDLE=4'd0,WR=4'd1,RD=4'd2,ROW_DIV=4'd3,ROW_SLOW=4'd4,ROW_A=4'd5,
               ROW_B=4'd6,KDEC=4'd7,IM=4'd8,DONE=4'd9,ROW_C=4'd10;
    reg [3:0] state;
    reg [31:0] base,addr,left,emit_left;
    reg valid_q,pad_q,cancelled;
    // W3 beat shaping: leading padding lanes and valid-lane mask.
    localparam LEAD_W=(P_BYTES<2)?1:$clog2(P_BYTES);
    reg [LEAD_W-1:0] lead_q;
    reg [P_BYTES-1:0] lane_q;
    // im2col position
    reg [15:0] row_req,row_rem,last_row,k_rem;
    reg last_ok;
    reg [7:0] oy,ox,c;
    reg [1:0] ky,kx;
    reg signed [11:0] iy,ix,iy0,ix0;
    reg signed [31:0] t1;
    reg [31:0] line_addr,px_addr;
    reg [15:0] wc;
    localparam ROW_W=(MAX_ROWS<2)?1:$clog2(MAX_ROWS+1);
    localparam COL_W=(MAX_ROW_BYTES<2)?1:$clog2(MAX_ROW_BYTES+1);
    reg tile_read,wide;
    reg [31:0] count_q;
    reg [COL_W-1:0] row_bytes,row_issue_left;
    reg [31:0] source_stride,source_row,origin;
    reg [16:0] origin_step_x;
    // V5 geometry: address step per pixel, vertical pad, padding byte
    wire [15:0] cstep=ENABLE_V5 ? v5_pstride : {8'd0,channels};
    wire [1:0] pady=ENABLE_V5 ? v5_pad_y : pad;
    wire [7:0] padv=ENABLE_V5 ? v5_pad_value : 8'd0;
    reg signed [17:0] origin_step_wrap;
    reg origin_cache_valid;
    reg [31:0] cached_base;
    reg [7:0] cached_height,cached_width,cached_channels,cached_out_width;
    reg [1:0] cached_kernel,cached_stride,cached_pad,cached_pady;
    reg [15:0] cached_cstep;
    wire request_tile=ENABLE_TILE_READ && cmd_tile_read && !cmd_write;
    wire [ROW_W+COL_W-1:0] request_total=cmd_rows[ROW_W-1:0]*cmd_row_bytes[COL_W-1:0];
    wire [3:0] request_kernel_area=kernel*kernel;
    wire [11:0] request_full_k=request_kernel_area*channels;
    wire [8:0] request_h={1'b0,height}+{6'd0,pady,1'b0}-{7'd0,kernel};
    wire [8:0] request_w={1'b0,width}+{6'd0,pad,1'b0}-{7'd0,kernel};
    wire [8:0] request_oh=(stride==2 ? (request_h>>1) : request_h)+9'd1;
    wire [8:0] request_ow=(stride==2 ? (request_w>>1) : request_w)+9'd1;
    wire [17:0] request_m=request_oh*request_ow;
    wire invalid_tile=cmd_rows==0 || cmd_rows>MAX_ROWS || cmd_row_bytes==0 ||
        cmd_row_bytes>MAX_ROW_BYTES || request_total!=cmd_bytes ||
        (!cmd_im2col && cmd_src_stride<cmd_row_bytes) ||
        (cmd_im2col && (cmd_k!=0 || cmd_row_bytes!={20'd0,request_full_k} ||
            channels==0 || out_width==0 || height==0 || width==0 ||
            (kernel!=1 && kernel!=3) || (stride!=1 && stride!=2) ||
            {1'b0,height}+{6'd0,pady,1'b0}<{7'd0,kernel} ||
            {1'b0,width}+{6'd0,pad,1'b0}<{7'd0,kernel} ||
            request_ow!={1'b0,out_width} || {16'd0,cmd_row}+cmd_rows>{14'd0,request_m}));
    wire request_origin_hit=request_tile && cmd_im2col && !invalid_tile && origin_cache_valid &&
        cmd_row==last_row+16'd1 && cmd_k==0 && cached_base==cmd_addr && cached_height==height &&
        cached_width==width && cached_channels==channels && cached_out_width==out_width && cached_cstep==cstep && cached_pady==pady &&
        cached_kernel==kernel && cached_stride==stride && cached_pad==pad;
    wire row_wrap=({1'b0,ox}+9'd1>={1'b0,out_width});
    wire [31:0] next_origin=origin+(row_wrap ?
        {{14{origin_step_wrap[17]}},origin_step_wrap} : {23'd0,origin_step_x});
    wire signed [11:0] next_iy0=iy0+(row_wrap?$signed({10'd0,stride}):12'sd0);
    wire signed [11:0] next_ix0=row_wrap ? -$signed({10'd0,pad}) : ix0+$signed({10'd0,stride});
    wire [16:0] x_back=({1'b0,out_width}-9'd1)*origin_step_x;
    wire signed [17:0] wc_step=(stride==2'd2)?$signed({1'b0,wc,1'b0}):$signed({2'b0,wc});
    wire signed [31:0] iy0_s=iy0, ix0_s=ix0;
    wire signed [31:0] w_s={24'd0,width}, c_s={16'd0,cstep};

    wire cancelling=cancelled || abort || error!=0;
    wire cur_pad=(iy<0) || (ix<0) || (iy>=$signed({4'd0,height})) || (ix>=$signed({4'd0,width}));
    wire streaming=(state==RD || state==IM);
    wire issuing=streaming && left!=0 && (!valid_q || m_ready) && !cancelling && !(ENABLE_ISSUE_HOLD && issue_hold);
    wire last_c=({1'b0,c}+9'd1>={1'b0,channels});
    wire last_kx=({1'b0,kx}+3'd1>={1'b0,kernel});
    // NHWC channels are contiguous. P8/C4 may combine two adjacent pixels,
    // but never cross a kernel row, an A row, or a valid/padding boundary.
    wire signed [11:0] pair_ix=ix+12'sd1;
    wire pair_pad=(iy<0) || (pair_ix<0) ||
        (iy>=$signed({4'd0,height})) || (pair_ix>=$signed({4'd0,width}));
    wire im_pair=wide && state==IM && c==0 && {channels,1'b0}==P_BYTES && cstep=={8'd0,channels} &&
        !last_kx && cur_pad==pair_pad && left>=P_BYTES &&
        (!tile_read || row_issue_left>=P_BYTES);
    wire [31:0] channel_left={24'd0,channels}-{24'd0,c};
    // W3 (C=1): kx..kx+n-1 of one kernel row are adjacent bytes. The local
    // memory reads any byte start (each lane takes the word holding its byte,
    // i.e. two adjacent words rotated), so one beat carries the whole run.
    // Leading padding is produced by shifting, trailing padding by a lane mask;
    // an all-padding run issues no RAM read.
    wire c1_run=ENABLE_WIDE_A_L0 && wide && state==IM && channels==8'd1;
    wire [2:0] c1_kleft={1'b0,kernel}-{1'b0,kx};
    wire [31:0] c1_limit=({29'd0,c1_kleft}<P_BYTES)?{29'd0,c1_kleft}:P_BYTES;
    wire row_out=(iy<0) || (iy>=$signed({4'd0,height}));
    wire signed [11:0] c1_avail=$signed({4'd0,width})-ix;
    wire signed [11:0] c1_neg=-ix;
    wire [31:0] im_limit=c1_run ? c1_limit : im_pair ? P_BYTES :
        (channel_left<P_BYTES ? channel_left:P_BYTES);
    wire [31:0] max_beat=wide ? (state==IM?im_limit:P_BYTES) : 1;
    wire [31:0] row_limit=tile_read && row_issue_left<max_beat ? row_issue_left:max_beat;
    wire [31:0] issue_count=left<row_limit?left:row_limit;
    wire signed [11:0] c1_n=$signed({9'd0,issue_count[2:0]});
    wire signed [11:0] c1_lead=row_out ? c1_n : (ix<0 ? (c1_neg<c1_n ? c1_neg : c1_n) : 12'sd0);
    wire signed [11:0] c1_end=(c1_avail<c1_n) ? ((c1_avail<0) ? 12'sd0 : c1_avail) : c1_n;
    wire c1_all_pad=c1_lead>=c1_end;
    reg [P_BYTES-1:0] c1_lanes;
    integer c1_j;
    always @* for(c1_j=0;c1_j<P_BYTES;c1_j=c1_j+1)
        c1_lanes[c1_j]=($signed(c1_j)>=c1_lead) && ($signed(c1_j)<c1_end);
    wire [31:0] issue_addr=(state==IM) ? px_addr+{24'd0,c}+(c1_run ? {{20{c1_lead[11]}},c1_lead} : 32'd0) : addr;
    wire issue_pad=(state==IM) && (c1_run ? c1_all_pad : cur_pad);
    wire [2:0] pixel_step=c1_run ? issue_count[2:0] : im_pair ? 3'd2 : 3'd1;
    wire [2:0] next_kx={1'b0,kx}+pixel_step;
    wire [31:0] pixel_bytes=c1_run ? {29'd0,issue_count[2:0]} :
        im_pair ? {23'd0,channels,1'b0} : {16'd0,cstep};

    assign cmd_ready=(state==IDLE) && !abort;
    assign busy=(state!=IDLE);
    assign lm_rd_en=issuing && !issue_pad;
    assign lm_rd_addr=issue_addr;
    assign m_valid=valid_q && !cancelling;
    assign m_last=m_valid && (emit_left==count_q);
    assign m_count=count_q;
    reg [P_BYTES*8-1:0] c1_word;
    integer c1_k;
    always @* begin
        c1_word=lm_rd_word<<(8*lead_q);
        for(c1_k=0;c1_k<P_BYTES;c1_k=c1_k+1)if(!lane_q[c1_k])c1_word[c1_k*8+:8]=8'd0;
    end
    assign m_word=pad_q?{P_BYTES{padv}}:(ENABLE_WIDE_A_L0 ? c1_word : lm_rd_word);
    // Scalar port stays the low byte of the emitted word (S2 contract).
    assign m_data=pad_q ? padv : (ENABLE_WIDE_A_L0 ? c1_word[7:0] : lm_rd_data);
    assign s_ready=(state==WR) && !cancelling;
    assign lm_wr_en=(state==WR) && s_valid && !cancelling;
    assign lm_wr_addr=addr;
    assign lm_wr_data=s_data;

    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            state<=IDLE;base<=0;addr<=0;left<=0;emit_left<=0;valid_q<=0;pad_q<=0;cancelled<=0;lead_q<=0;lane_q<={P_BYTES{1'b1}};
            done<=0;error<=0;row_req<=0;row_rem<=0;last_row<=0;k_rem<=0;last_ok<=0;
            oy<=0;ox<=0;c<=0;ky<=0;kx<=0;iy<=0;ix<=0;iy0<=0;ix0<=0;t1<=0;
            line_addr<=0;px_addr<=0;wc<=0;
            wide<=0;count_q<=1;tile_read<=0;row_bytes<=0;row_issue_left<=0;
            source_stride<=0;source_row<=0;origin<=0;origin_step_x<=0;origin_step_wrap<=0;
            origin_cache_valid<=0;cached_base<=0;cached_height<=0;cached_width<=0;cached_channels<=0;
            cached_out_width<=0;cached_kernel<=0;cached_stride<=0;cached_pad<=0;cached_cstep<=0;cached_pady<=0;
        end else begin
            done<=0;
            if(state!=IDLE && state!=DONE && abort) begin
                cancelled<=1; if(error==0) error<=4'd4;
                origin_cache_valid<=0;
                if(tile_read)last_ok<=0;
            end
            // Output stage shared by linear and im2col reads.
            if(!valid_q || m_ready) begin
                valid_q<=issuing; pad_q<=issue_pad;count_q<=issue_count;
                lead_q<=c1_run ? c1_lead[LEAD_W-1:0] : {LEAD_W{1'b0}};
                lane_q<=c1_run ? c1_lanes : {P_BYTES{1'b1}};
            end
            if(issuing)begin
                left<=left-issue_count;
                if(tile_read)begin
                    if(row_issue_left==issue_count)begin
                        row_issue_left<=row_bytes;
                    end else row_issue_left<=row_issue_left-issue_count;
                end
            end
            if(streaming && valid_q && m_ready && !cancelling) begin
                emit_left<=emit_left-count_q;
                if(emit_left==count_q) state<=DONE;
            end
            if(streaming && cancelling) begin valid_q<=0; state<=DONE; end
            if(tile_read && cancelling && state!=IDLE && state!=DONE)begin
                valid_q<=0;last_ok<=0;origin_cache_valid<=0;state<=DONE;
            end else case(state)
                IDLE: if(cmd_valid && cmd_ready) begin
                    base<=cmd_addr;addr<=cmd_addr;left<=cmd_bytes;emit_left<=cmd_bytes;
                    cancelled<=0;error<=0;valid_q<=0;row_req<=cmd_row;k_rem<=cmd_k;
                    tile_read<=request_tile;wide<=cmd_wide;
                    if(request_tile)last_ok<=0;
                    // Cache ownership includes all geometry and the base.
                    // Only the immediately next global row can reuse origin.
                    if(cmd_im2col)begin
                        origin_cache_valid<=request_tile && !invalid_tile;
                        cached_base<=cmd_addr;cached_height<=height;cached_width<=width;cached_channels<=channels;
                        cached_out_width<=out_width;cached_kernel<=kernel;cached_stride<=stride;cached_pad<=pad;
                        cached_cstep<=cstep;cached_pady<=pady;
                    end
                    row_bytes<=cmd_row_bytes[COL_W-1:0];row_issue_left<=cmd_row_bytes[COL_W-1:0];
                    source_stride<=cmd_src_stride;source_row<=cmd_addr;
                    if(cmd_bytes==0 || (request_tile && invalid_tile)) begin error<=4'd1; state<=DONE; end
                    else if(cmd_write) state<=WR;
                    else if(request_origin_hit)begin
                        origin<=next_origin;line_addr<=next_origin;px_addr<=next_origin;
                        iy0<=next_iy0;ix0<=next_ix0;iy<=next_iy0;ix<=next_ix0;ky<=0;kx<=0;c<=0;
                        if(row_wrap)begin ox<=0;oy<=oy+8'd1;end else ox<=ox+8'd1;
                        last_row<=cmd_row;state<=IM;
                    end
                    else if(cmd_im2col) state<=ROW_DIV;
                    else state<=RD;
                end
                WR: begin
                    if(cancelling) state<=DONE;
                    else if(s_valid) begin
                        addr<=addr+1;left<=left-1;
                        if(s_last!=(left==1)) begin error<=4'd3; state<=DONE; end
                        else if(left==1) state<=DONE;
                    end
                end
                RD: if(issuing)begin
                    if(tile_read && row_issue_left==issue_count)begin addr<=source_row+source_stride;source_row<=source_row+source_stride;end
                    else addr<=addr+issue_count;
                end
                ROW_DIV: begin
                    if(row_req==0) begin oy<=0; ox<=0; state<=ROW_A; end
                    else if(last_ok && row_req==last_row+16'd1) begin
                        if({1'b0,ox}+9'd1>={1'b0,out_width}) begin ox<=0; oy<=oy+8'd1; end
                        else ox<=ox+8'd1;
                        state<=ROW_A;
                    end else begin row_rem<=row_req; oy<=0; state<=ROW_SLOW; end
                end
                ROW_SLOW: begin
                    if(row_rem>={8'd0,out_width}) begin row_rem<=row_rem-{8'd0,out_width}; oy<=oy+8'd1; end
                    else begin ox<=row_rem[7:0]; state<=ROW_A; end
                end
                ROW_A: begin
                    iy0<=(tile_read ? ((stride==2'd2)?$signed({3'd0,oy,1'b0}):$signed({4'd0,oy})) :
                        $signed({4'd0,(stride==2'd2)?{oy[6:0],1'b0}:oy}))-$signed({10'd0,pady});
                    ix0<=(tile_read ? ((stride==2'd2)?$signed({3'd0,ox,1'b0}):$signed({4'd0,ox})) :
                        $signed({4'd0,(stride==2'd2)?{ox[6:0],1'b0}:ox}))-$signed({10'd0,pad});
                    wc<={8'd0,width}*cstep;
                    origin_step_x<=(stride==2'd2)?{cstep,1'b0}:{1'b0,cstep};
                    last_row<=row_req; last_ok<=1;
                    state<=ROW_B;
                end
                ROW_B: begin
                    // Signed pixel offset of (iy0, ix0); may lie in the padding.
                    t1<=iy0_s*w_s+ix0_s;
                    origin_step_wrap<=wc_step-$signed({1'b0,x_back});
                    state<=ROW_C;
                end
                ROW_C: begin
                    line_addr<=base+t1*c_s; px_addr<=base+t1*c_s;
                    origin<=base+t1*c_s;
                    iy<=iy0; ix<=ix0; ky<=0; kx<=0; c<=0;
                    state<=KDEC;
                end
                KDEC: begin
                    // Advance to the starting K index (0 for K <= MAX_K).
                    if(k_rem>={8'd0,channels}) begin
                        k_rem<=k_rem-{8'd0,channels};
                        if(!last_kx) begin kx<=kx+2'd1; ix<=ix+12'sd1; px_addr<=px_addr+{16'd0,cstep}; end
                        else begin
                            kx<=0; ix<=ix0; ky<=ky+2'd1; iy<=iy+12'sd1;
                            line_addr<=line_addr+{16'd0,wc}; px_addr<=line_addr+{16'd0,wc};
                        end
                    end else begin c<=k_rem[7:0]; state<=IM; end
                end
                IM: if(issuing) begin
                    if(tile_read && row_issue_left==issue_count && left>issue_count)begin
                        origin<=next_origin;line_addr<=next_origin;px_addr<=next_origin;
                        iy0<=next_iy0;ix0<=next_ix0;iy<=next_iy0;ix<=next_ix0;
                        ky<=0;kx<=0;c<=0;
                        if(row_wrap)begin ox<=0;oy<=oy+8'd1;end else ox<=ox+8'd1;
                        row_req<=row_req+16'd1;last_row<=row_req+16'd1;
                    end else if(wide)begin
                        if(issue_count<channel_left)c<=c+issue_count[7:0];
                        else begin
                            c<=0;
                            if(next_kx<{1'b0,kernel})begin
                                kx<=next_kx[1:0];ix<=ix+$signed({10'd0,pixel_step});px_addr<=px_addr+pixel_bytes;
                            end else begin
                                kx<=0;ix<=ix0;ky<=ky+2'd1;iy<=iy+12'sd1;
                                line_addr<=line_addr+{16'd0,wc};px_addr<=line_addr+{16'd0,wc};
                            end
                        end
                    end else if(!last_c) c<=c+8'd1;
                    else begin
                        c<=0;
                        if(!last_kx) begin kx<=kx+2'd1; ix<=ix+12'sd1; px_addr<=px_addr+{16'd0,cstep}; end
                        else begin
                            kx<=0; ix<=ix0; ky<=ky+2'd1; iy<=iy+12'sd1;
                            line_addr<=line_addr+{16'd0,wc}; px_addr<=line_addr+{16'd0,wc};
                        end
                    end
                end
                DONE: begin done<=1; state<=IDLE; valid_q<=0;if(tile_read)last_ok<=0;end
                default: begin error<=4'd3; state<=DONE; end
            endcase
        end
    end
endmodule
