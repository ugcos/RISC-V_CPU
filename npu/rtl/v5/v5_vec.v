`timescale 1ns/1ps
// V5 vector unit (H-C): element-wise ops on dense local HWC buffers, 8 lanes
// (one P_COLS-byte word = 8 channels) per output word. Uses the local-memory
// read port (one clock latency) and the out port while the scheduler is idle.
//   op 0 MAX : dst[y][x][c] = max_{|dy|,|dx|<=2} src0[y+dy][x+dx][c], outside = pad
//              (5x5, stride 1, pad 2; SPP 9/13 are cascades of this op)
//   op 1 UPS : dst[y][x][c] = src0[y/2][x/2][c]   (dst is 2H x 2W)
//   op 2 ADD : dst[i] = sat8(src0[i] + src1[i])
// One read slot per clock (MAX 25, UPS 1, ADD 2 per output word).
module v5_vec #(parameter P=8) (
    input wire clk, input wire rst_n,
    input wire start, input wire [1:0] op,
    input wire [31:0] src0, input wire [31:0] src1, input wire [31:0] dst,
    input wire [15:0] h, input wire [15:0] w, input wire [15:0] c,   // input geometry, c multiple of P
    input wire [7:0] pad,
    output reg busy, output reg done,
    output wire rd_en, output wire [31:0] rd_addr, input wire [P*8-1:0] rd_word,
    output reg out_valid, output reg [31:0] out_addr, output reg [P*8-1:0] out_data
);
    localparam OP_MAX=0, OP_UPS=1, OP_ADD=2;
    reg [1:0] opq; reg [7:0] padq;
    reg [15:0] H, W, C, HO, WO;
    reg [31:0] WC;                          // input row bytes
    // output position
    reg [15:0] oy, ox, cw; reg [31:0] optr;
    // read slot state
    reg [4:0] slot; reg signed [3:0] dy, dx;
    reg [31:0] center, saddr;              // MAX/ADD centre (src0), current slot address
    reg [31:0] s1ptr;                       // ADD second operand
    reg [31:0] urow, upix;                  // UPS source row / pixel base
    reg running;
    // folding (data of the slot issued last clock)
    reg f_v, f_pad, f_last; reg [4:0] f_slot; reg [31:0] f_oaddr;
    reg [P*8-1:0] acc;
    wire [4:0] nslots=(opq==OP_MAX)?5'd25:(opq==OP_ADD)?5'd2:5'd1;
    wire signed [17:0] yy=$signed({2'b0,oy})+dy, xx=$signed({2'b0,ox})+dx;
    wire in_img=(opq!=OP_MAX) || (yy>=0 && yy<$signed({2'b0,H}) && xx>=0 && xx<$signed({2'b0,W}));
    wire [31:0] cur_addr=(opq==OP_MAX)?saddr:(opq==OP_ADD)?((slot==0)?center:s1ptr):(upix+{cw,3'd0});
    assign rd_en=running && in_img;
    assign rd_addr=cur_addr;
    wire last_slot=(slot==nslots-1'b1);
    wire last_cw=(cw==C/P-1), last_ox=(ox==WO-1), last_oy=(oy==HO-1);
    integer i;
    reg [P*8-1:0] in_w, nacc;
    reg signed [8:0] sum;
    always @* begin
        in_w=f_pad ? {P{padq}} : rd_word;
        nacc=acc;
        for(i=0;i<P;i=i+1) begin
            if(opq==OP_MAX) begin
                if(f_slot==0 || $signed(in_w[i*8+:8])>$signed(acc[i*8+:8])) nacc[i*8+:8]=in_w[i*8+:8];
            end else if(opq==OP_ADD) begin
                sum=$signed(acc[i*8+:8])+$signed(in_w[i*8+:8]);
                if(f_slot==0) nacc[i*8+:8]=in_w[i*8+:8];
`ifdef MUT_ADD_NOSAT
                else nacc[i*8+:8]=sum[7:0];          // mutation (sim only): add without saturation
`else
                else nacc[i*8+:8]=(sum>127)?8'h7f:(sum<-128)?8'h80:sum[7:0];
`endif
            end else nacc[i*8+:8]=in_w[i*8+:8];
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            busy<=0; done<=0; running<=0; opq<=0; padq<=0; H<=0; W<=0; C<=0; HO<=0; WO<=0; WC<=0;
            oy<=0; ox<=0; cw<=0; optr<=0; slot<=0; dy<=0; dx<=0; center<=0; saddr<=0; s1ptr<=0; urow<=0; upix<=0;
            f_v<=0; f_pad<=0; f_last<=0; f_slot<=0; f_oaddr<=0; acc<=0; out_valid<=0; out_addr<=0; out_data<=0;
        end else begin
            done<=0; out_valid<=0;
            if(start && !busy) begin
                busy<=1; running<=1; opq<=op; padq<=pad; H<=h; W<=w; C<=c;
                HO<=(op==OP_UPS)?{h[14:0],1'b0}:h; WO<=(op==OP_UPS)?{w[14:0],1'b0}:w;
                WC<=w*c;
                oy<=0; ox<=0; cw<=0; optr<=dst; slot<=0; dy<=-2; dx<=-2;
                center<=src0; saddr<=src0-{w*c,1'b0}-{c,1'b0}; s1ptr<=src1; urow<=src0; upix<=src0;
            end
            // fold the slot issued last clock
            f_v<=running; f_pad<=!in_img; f_slot<=slot; f_last<=running && last_slot; f_oaddr<=optr;
            if(f_v) begin
                acc<=nacc;
                if(f_last) begin out_valid<=1; out_addr<=f_oaddr; out_data<=nacc; end
            end
            if(running) begin
                if(!last_slot) begin
                    slot<=slot+1'b1;
                    if(opq==OP_MAX) begin
                        if(dx==2) begin dx<=-2; dy<=dy+1'b1; saddr<=saddr+WC-{C,2'b0}; end
                        else begin dx<=dx+1'b1; saddr<=saddr+C; end
                    end
                end else begin
                    // next output word
                    slot<=0; dy<=-2; dx<=-2; optr<=optr+P;
                    center<=center+P; s1ptr<=s1ptr+P;
                    saddr<=center+P-{WC,1'b0}-{C,1'b0};
                    if(!last_cw) cw<=cw+1'b1;
                    else begin
                        cw<=0;
                        if(!last_ox) begin
                            ox<=ox+1'b1;
`ifdef MUT_UPS_SHIFT
                            if(!ox[0]) upix<=upix+C;         // mutation (sim only): upsample off by one pixel
`else
                            if(ox[0]) upix<=upix+C;          // UPS: source x advances every 2nd output x
`endif
                        end else begin
                            ox<=0;
                            if(!last_oy) begin
                                oy<=oy+1'b1;
                                if(oy[0]) begin urow<=urow+WC; upix<=urow+WC; end
                                else upix<=urow;
                            end else running<=0;
                        end
                    end
                end
            end
            if(busy && !running && !f_v && !out_valid) begin busy<=0; done<=1; end
        end
    end
endmodule
