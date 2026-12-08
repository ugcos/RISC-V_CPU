`timescale 1ns/1ps
// V3.1 NHWC -> A[row, k] segment generator.
//
// opt_en=0: identical sequence and segment sizes to V3 v3_im2col_addr
//           (one kx position per segment, iterative division loops).
// opt_en=1: (a) row/k positions are tracked incrementally for the sequential
//           requests the scheduler issues, falling back to the V3 loops for
//           any other request; (b) horizontally adjacent kx positions that are
//           all inside the image (or all padding) are merged into one segment,
//           because NHWC makes them contiguous: (iy*W+ix+1)*C = (iy*W+ix)*C+C.
// The bytes delivered for A[row, k] are identical in both modes.
module v32_im2col_addr (
    input wire clk,rst_n,start,clear,opt_en,
    input wire [31:0] base,
    input wire [15:0] row_index,k_index,remaining,
    input wire [7:0] height,width,channels,out_width,
    input wire [1:0] kernel,stride,pad,
    output reg busy,done,zero_pad,
    output reg [31:0] address,
    output reg [15:0] count
);
    localparam IDLE=0,ROW=1,CHAN=2,KROW=3,COORD=4,PIXEL=5,ADDR=6;
    reg [2:0] state;
    reg [15:0] row_rem,k_rem,oy,kpos,ky;
    reg [7:0] ch,ox,kx;
    reg signed [17:0] iy,ix;
    reg [25:0] pixel;
    reg [15:0] req_row,req_k;
    reg [7:0] run;
    reg [15:0] seg_bytes;
    // incremental cache (valid only within one scheduler job)
    reg row_ok,k_ok;
    reg [15:0] c_row,c_oy,c_knext,c_ky;
    reg [7:0] c_ox,c_kx;
    wire row_same=row_ok && row_index==c_row;
    wire row_next=row_ok && row_index==c_row+16'd1;
    wire fast_row=opt_en && (row_same || row_next);
    wire fast_k=opt_en && (k_index==16'd0 || (k_ok && row_same && k_index==c_knext));
    wire [7:0] next_ox=(c_ox+8'd1==out_width)?8'd0:c_ox+8'd1;
    wire [15:0] next_oy=(c_ox+8'd1==out_width)?c_oy+16'd1:c_oy;
    // run length of this segment in kx positions
    wire signed [17:0] w_s=$signed({10'd0,width});
    wire signed [17:0] h_s=$signed({10'd0,height});
    wire [7:0] kleft={6'd0,kernel}-kx;
    wire row_out=iy<0 || iy>=h_s;
    wire left_pad=ix<0;
    wire right_pad=ix>=w_s;
    wire signed [17:0] neg_ix=-ix;
    wire signed [17:0] room=w_s-ix;
    wire [7:0] run_opt=row_out||right_pad ? kleft :
                       left_pad ? (neg_ix<$signed({10'd0,kleft}) ? neg_ix[7:0] : kleft) :
                       (room<$signed({10'd0,kleft}) ? room[7:0] : kleft);
    wire [7:0] run_now=opt_en ? run_opt : 8'd1;
    wire [15:0] seg_now={8'd0,run_now}*{8'd0,channels}-{8'd0,ch};
    always @(posedge clk or negedge rst_n) begin
      if(!rst_n) begin
        state<=IDLE;busy<=0;done<=0;zero_pad<=0;address<=0;count<=0;
        row_rem<=0;k_rem<=0;oy<=0;kpos<=0;ky<=0;ch<=0;ox<=0;kx<=0;iy<=0;ix<=0;pixel<=0;
        req_row<=0;req_k<=0;run<=0;seg_bytes<=0;
        row_ok<=0;k_ok<=0;c_row<=0;c_oy<=0;c_knext<=0;c_ky<=0;c_ox<=0;c_kx<=0;
      end else begin
        done<=0;
        if(clear) begin row_ok<=0;k_ok<=0; end
        case(state)
          IDLE:if(start)begin
            busy<=1;req_row<=row_index;req_k<=k_index;
            if(fast_row && fast_k) begin
              oy<=row_same?c_oy:next_oy; ox<=row_same?c_ox:next_ox;
              if(k_index==16'd0) begin ky<=0;kx<=0;ch<=0; end
              else begin ky<=c_ky;kx<=c_kx;ch<=0; end
              state<=COORD;
            end else begin
              row_rem<=row_index;k_rem<=k_index;oy<=0;kpos<=0;ky<=0;state<=ROW;
            end
          end
          ROW:if(row_rem>={8'd0,out_width})begin
            row_rem<=row_rem-{8'd0,out_width};oy<=oy+16'd1;
          end else begin ox<=row_rem[7:0];state<=CHAN;end
          CHAN:if(k_rem>={8'd0,channels})begin
            k_rem<=k_rem-{8'd0,channels};kpos<=kpos+16'd1;
          end else begin ch<=k_rem[7:0];state<=KROW;end
          KROW:if(kpos>={14'd0,kernel})begin
            kpos<=kpos-{14'd0,kernel};ky<=ky+16'd1;
          end else begin kx<=kpos[7:0];state<=COORD;end
          COORD:begin
            iy<=$signed({2'd0,oy})*$signed({16'd0,stride})+$signed({2'd0,ky})-$signed({16'd0,pad});
            ix<=$signed({10'd0,ox})*$signed({16'd0,stride})+$signed({10'd0,kx})-$signed({16'd0,pad});
            state<=PIXEL;
          end
          PIXEL:begin
            zero_pad<=iy<0 || ix<0 || iy>=h_s || ix>=w_s;
            run<=run_now;seg_bytes<=seg_now;
            count<=remaining<seg_now ? remaining : seg_now;
            pixel<=iy[17:0]*width+ix[17:0];state<=ADDR;
          end
          ADDR:begin
            address<=base+pixel*channels+{24'd0,ch};done<=1;busy<=0;state<=IDLE;
            row_ok<=1;c_row<=req_row;c_oy<=oy;c_ox<=ox;
            c_knext<=req_k+count;
            if(count==seg_bytes) begin
              k_ok<=1;
              if(kx+run>={6'd0,kernel}) begin c_ky<=ky+16'd1;c_kx<=0; end
              else begin c_ky<=ky;c_kx<=kx+run; end
            end else k_ok<=0;
          end
          default:state<=IDLE;
        endcase
      end
    end
endmodule
