`timescale 1ns/1ps
// V5 layer engine (H-B: 1x1 / prediction convolutions on the V4.1 GEMM core).
// Descriptors (16 x 32-bit words, 64 B each) are read from DDR; see
// reports/V5_descriptor.md. Per layer, per N block of NB output channels:
//   W  : BT[NB][K] DDR -> local 0x4_0000            (whole block resident)
//   P  : {bias,mult}[NB] DDR -> local 0x7_0000
//   LUT: shared 256 B table (written to both tables of every lane) or NB
//        per-channel tables (channel c -> lane c%8, table (c/8)%2)
//   bands of BM rows (ping-pong, three concurrent stages):
//     load A rows DDR -> local 0x5_0000 + (i%2)*0x8000 (row stride a_stride)
//     GEMM task on the scheduler -> local 0x6_0000 + (i%2)*0x8000 (dense, NB/row)
//     store C rows local -> DDR (row stride c_stride, channel slice) with strobes
// DDR rows may start at any 16-byte boundary and have a multiple of 16 bytes
// (concat slices); the packer/unpacker work on 16-byte halves. A flat store
// (c_flat) writes rows*NB contiguous bytes with a byte-exact final strobe.
// stop_after: the engine stops after that layer index (debug).
module v5_layer_engine #(parameter P_COLS=8, parameter LEN_W=24, parameter PERF_LAYERS=256) (
    input wire clk, input wire rst_n,
    input wire start, input wire [31:0] desc_base, input wire [15:0] first_layer,
    input wire [15:0] stop_after,
    output reg busy, output reg done, output reg [7:0] error, output reg [15:0] cur_layer,
    output reg [31:0] run_cycles,
    // perf readback: PERF_LAYERS x 8 words
    input wire [12:0] perf_raddr, output reg [31:0] perf_rdata,
    // DMA
    output reg own,
    output reg rd_cmd_valid, input wire rd_cmd_ready,
    output reg [31:0] rd_cmd_addr, output reg [LEN_W-1:0] rd_cmd_lines,
    input wire rd_valid, input wire [255:0] rd_data, output wire rd_ready,
    input wire rd_idle,
    output reg wr_cmd_valid, input wire wr_cmd_ready,
    output reg [31:0] wr_cmd_addr, output reg [LEN_W-1:0] wr_cmd_lines,
    output wire wr_valid, input wire wr_ready,
    output wire [255:0] wr_data, output wire [31:0] wr_strb,
    input wire wr_idle, input wire dma_err,
    // local memory line ports
    output reg lw_en, output reg [31:0] lw_addr, output reg [255:0] lw_data, output reg [31:0] lw_strb,
    output wire lr_en, output wire [31:0] lr_addr, input wire [255:0] lr_data,
    // scheduler
    output reg s_start, input wire s_busy, input wire s_done, input wire [7:0] s_error,
    output reg [31:0] s_m, output reg [31:0] s_n, output reg [31:0] s_k,
    output reg [31:0] s_a, output reg [31:0] s_bt, output reg [31:0] s_c,
    output reg [31:0] s_astr, output reg [31:0] s_bstr, output reg [31:0] s_cstr,
    output reg [31:0] s_bias, output reg [4:0] s_shift, output reg s_lut,
    // im2col (op 2/3)
    output reg s_im2col, output reg [7:0] s_h, output reg [7:0] s_w, output reg [7:0] s_ch, output reg [7:0] s_ow,
    output reg s_s2, output reg [15:0] s_pstride, output reg [7:0] s_padv,
    // vector unit (op 4/5/6)
    output reg v_start, output reg [1:0] v_op, output reg [31:0] v_src0, output reg [31:0] v_src1, output reg [31:0] v_dst,
    output reg [15:0] v_h, output reg [15:0] v_w, output reg [15:0] v_c, output reg [7:0] v_pad,
    input wire v_busy, input wire v_done,
    // output-pipe LUT RAM write port
    output reg lut_we, output reg [8:0] lut_addr, output reg [P_COLS-1:0] lut_mask, output reg [7:0] lut_wdata
);
    localparam [31:0] L_W=32'h40000, L_A=32'h50000, L_C=32'h60000, L_P=32'h70000, BUF=32'h8000;
    // ---------------- descriptor ----------------
    reg [31:0] d [0:31];
    wire [3:0] d_op=d[0][3:0];
    wire d_act=d[0][4], d_lut_lane=d[0][5], d_cflat=d[0][7];
    wire [31:0] d_m=d[1];
    wire [15:0] d_n=d[2][15:0], d_k=d[2][31:16];
    wire [31:0] d_a=d[3]; wire [15:0] d_astr=d[4][15:0], d_bm=d[4][31:16];
    wire [31:0] d_c=d[5]; wire [15:0] d_cstr=d[6][15:0], d_nb=d[6][31:16];
    wire [31:0] d_w=d[7], d_p=d[8], d_l=d[9];
    wire [4:0] d_shift=d[10][4:0];

    // ================= loader (DDR -> local / LUT / descriptor) =================
    // job: rows of rbytes (multiple of 16) from src (16-aligned) with stride sstr,
    // packed densely to dst (16-aligned). kind 0 local, 1 LUT, 2 descriptor,
    // 3 fill: write ld_rbytes bytes of ld_fill at dst (no DMA; padding rows).
    reg ld_go; reg [1:0] ld_kind; reg [7:0] ld_fill; reg [31:0] ld_src, ld_sstr, ld_dst; reg [LEN_W-1:0] ld_rows, ld_rbytes;
    reg ld_lut_lane, ld_lut_tbl; // LUT: per-channel tables / table bit for shared
    reg ld_busy;
    // issue side
    reg [LEN_W-1:0] li_r; reg [31:0] li_src; reg li_on;
    wire [LEN_W-1:0] ld_hn=ld_rbytes[LEN_W-1:4];
    wire [LEN_W-1:0] li_lines=({{(LEN_W-1){1'b0}},li_src[4]}+ld_hn+1'b1)>>1;
    // consume side
    reg [LEN_W-1:0] lc_r, lc_li; reg [31:0] lc_src; reg lc_on;
    wire lc_p=lc_src[4];
    wire [LEN_W-1:0] lc_lines=({{(LEN_W-1){1'b0}},lc_p}+ld_hn+1'b1)>>1;
    wire [LEN_W:0] pos0={lc_li,1'b0};
    wire take0=(pos0>={{LEN_W{1'b0}},lc_p}) && (pos0-lc_p<{1'b0,ld_hn});
    wire take1=(pos0+1-lc_p<{1'b0,ld_hn});
    reg [31:0] dp; reg [127:0] pend; reg pend_v; reg pend_dummy;   // dummy: dst started at a 16-byte phase
    // fill job
    reg fl_on; reg [31:0] fl_addr, fl_end;
    reg flushing;
    // LUT serializer
    reg [255:0] lut_line; reg [5:0] lut_cnt; reg lut_busy; reg [12:0] lut_e;
    wire ld_accept=lc_on && !(ld_kind==1 && lut_busy) && !flushing;
    assign rd_ready=own && ld_accept;
    wire rfire=rd_valid && rd_ready;
    reg [4:0] dsc_i;
    integer dk;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            ld_busy<=0; li_r<=0; li_src<=0; li_on<=0; lc_r<=0; lc_li<=0; lc_src<=0; lc_on<=0;
            dp<=0; pend<=0; pend_v<=0; pend_dummy<=0; flushing<=0; fl_on<=0; fl_addr<=0; fl_end<=0; rd_cmd_valid<=0; rd_cmd_addr<=0; rd_cmd_lines<=0;
            lw_en<=0; lw_addr<=0; lw_data<=0; lw_strb<=0;
            lut_line<=0; lut_cnt<=0; lut_busy<=0; lut_e<=0; lut_we<=0; lut_addr<=0; lut_mask<=0; lut_wdata<=0;
            dsc_i<=0;
            for(dk=0;dk<32;dk=dk+1) d[dk]<=0;
        end else begin
            lw_en<=0; lut_we<=0;
            if(ld_go&&!ld_busy) begin
                ld_busy<=1; li_r<=0; li_src<=ld_src; lc_r<=0; lc_li<=0; lc_src<=ld_src; lut_e<=0; dsc_i<=0;
                li_on<=(ld_rows!=0)&&(ld_kind!=3); lc_on<=(ld_rows!=0)&&(ld_kind!=3);
                dp<=ld_dst; pend_v<=ld_dst[4]&&(ld_kind==0); pend_dummy<=ld_dst[4]&&(ld_kind==0);
                flushing<=(ld_kind==3)||(ld_rows==0);
                fl_on<=(ld_kind==3)&&(ld_rbytes!=0); fl_addr<={ld_dst[31:5],5'd0}; fl_end<=ld_dst+ld_rbytes;
            end
            // commands: one per row
            if(rd_cmd_valid&&rd_cmd_ready) rd_cmd_valid<=0;
            else if(li_on&&!rd_cmd_valid) begin
                rd_cmd_valid<=1; rd_cmd_addr<={li_src[31:5],5'd0}; rd_cmd_lines<=li_lines;
                li_src<=li_src+ld_sstr; li_r<=li_r+1'b1;
                if(li_r==ld_rows-1'b1) li_on<=0;
            end
            // consume lines
            if(rfire) begin
                if(ld_kind==2) begin
                    d[dsc_i]<=rd_data[31:0];   d[dsc_i+1]<=rd_data[63:32];
                    d[dsc_i+2]<=rd_data[95:64]; d[dsc_i+3]<=rd_data[127:96];
                    d[dsc_i+4]<=rd_data[159:128]; d[dsc_i+5]<=rd_data[191:160];
                    d[dsc_i+6]<=rd_data[223:192]; d[dsc_i+7]<=rd_data[255:224];
                    dsc_i<=dsc_i+5'd8;
                end else if(ld_kind==1) begin
                    lut_line<=rd_data; lut_cnt<=0; lut_busy<=1;
                end else begin
                    // append taken halves at dp (local memory)
                    case({take1,take0})
                    2'b11: if(pend_v) begin
                               lw_en<=1; lw_addr<={dp[31:5],5'd0}; lw_data<={rd_data[127:0],pend};
                               lw_strb<=pend_dummy?32'hffff0000:32'hffffffff; pend_dummy<=0;
                               pend<=rd_data[255:128]; dp<=dp+32;
                           end else begin
                               lw_en<=1; lw_addr<={dp[31:5],5'd0}; lw_data<=rd_data; lw_strb<=32'hffffffff; dp<=dp+32;
                           end
                    2'b01: if(pend_v) begin
                               lw_en<=1; lw_addr<={dp[31:5],5'd0}; lw_data<={rd_data[127:0],pend};
                               lw_strb<=pend_dummy?32'hffff0000:32'hffffffff; pend_dummy<=0;
                               pend_v<=0; dp<=dp+16;
                           end else begin pend<=rd_data[127:0]; pend_v<=1; dp<=dp+16; end
                    2'b10: if(pend_v) begin
                               lw_en<=1; lw_addr<={dp[31:5],5'd0}; lw_data<={rd_data[255:128],pend};
                               lw_strb<=pend_dummy?32'hffff0000:32'hffffffff; pend_dummy<=0;
                               pend_v<=0; dp<=dp+16;
                           end else begin pend<=rd_data[255:128]; pend_v<=1; dp<=dp+16; end
                    default: ;
                    endcase
                end
                if(lc_li==lc_lines-1'b1) begin
                    lc_li<=0; lc_src<=lc_src+ld_sstr; lc_r<=lc_r+1'b1;
                    if(lc_r==ld_rows-1'b1) begin lc_on<=0; flushing<=1; end
                end else lc_li<=lc_li+1'b1;
            end
            // LUT serializer: one entry per clock
            if(lut_busy) begin
                lut_we<=1; lut_wdata<=lut_line[lut_cnt*8+:8];
`ifdef MUT_LUT_BIT
                if(lut_e==13'd170) lut_wdata<=lut_line[lut_cnt*8+:8]^8'h04;   // mutation: one LUT bit
`endif
                if(ld_lut_lane) begin
                    // entry e: channel e/256 -> lane (e/256)%8, table (e/2048)%2
                    lut_addr<={lut_e[11],lut_e[7:0]}; lut_mask<={{(P_COLS-1){1'b0}},1'b1}<<lut_e[10:8];
                end else begin
                    lut_addr<={ld_lut_tbl,lut_e[7:0]}; lut_mask<={P_COLS{1'b1}};
                end
                lut_e<=lut_e+1'b1; lut_cnt<=lut_cnt+1'b1;
                if(lut_cnt==31) lut_busy<=0;
            end
            // fill: one line per clock, 16-byte granular strobes
            if(fl_on) begin
                lw_en<=1; lw_addr<=fl_addr; lw_data<={32{ld_fill}};
                lw_strb<={(fl_addr+32'd16<fl_end && fl_addr+32'd16>=ld_dst)?16'hffff:16'h0,
                          (fl_addr<fl_end && fl_addr>=ld_dst)?16'hffff:16'h0};
                fl_addr<=fl_addr+32'd32;
                if(fl_addr+32'd32>=fl_end) fl_on<=0;
            end
            // end of job
            if(flushing&&!lw_en&&!lut_busy&&!fl_on) begin
                if(pend_v&&!pend_dummy&&ld_kind==0) begin
                    lw_en<=1; lw_addr<={dp[31:5],5'd0}; lw_data<={128'd0,pend}; lw_strb<=32'h0000ffff; pend_v<=0;
                end else if(!rd_cmd_valid) begin flushing<=0; ld_busy<=0; end
            end
        end
    end

    // ================= storer (local C -> DDR) =================
    reg st_go; reg [31:0] st_src, st_dst, st_dstr; reg [LEN_W-1:0] st_rows, st_rbytes, st_total; reg st_flat;
    reg st_busy;
    // issue side
    reg [LEN_W-1:0] si_r; reg [31:0] si_dst; reg si_on;
    wire [LEN_W-1:0] st_hn=(st_rbytes+15)>>4;
    wire [LEN_W-1:0] si_lines=({{(LEN_W-1){1'b0}},si_dst[4]}+st_hn+1'b1)>>1;
    // local line reader -> half queue (4 halves)
    reg [LEN_W-1:0] sr_lines_left; reg [31:0] sr_addr; reg sr_inflight;
    reg [127:0] hq [0:3]; reg [2:0] hq_n;
    // builder
    reg [LEN_W-1:0] sb_r, sb_li; reg [31:0] sb_dst; reg sb_on;
    wire sb_p=sb_dst[4];
    wire [LEN_W-1:0] sb_lines=({{(LEN_W-1){1'b0}},sb_p}+st_hn+1'b1)>>1;
    wire [LEN_W:0] spos0={sb_li,1'b0};
    wire v0=(spos0>={{LEN_W{1'b0}},sb_p}) && (spos0-sb_p<{1'b0,st_hn});
    wire v1=(spos0+1-sb_p<{1'b0,st_hn});
    wire [LEN_W:0] h0i=spos0-sb_p, h1i=spos0+1-sb_p;   // half index within the row
    wire [4:0] lastb=st_rbytes[3:0];                   // bytes in the final half (0 = 16)
    function [15:0] hmask; input [LEN_W:0] hi; input [LEN_W-1:0] hn; input [3:0] lb;
        begin hmask=(hi==hn-1 && lb!=0) ? ((16'h1<<lb)-1'b1) : 16'hffff; end endfunction
    wire [1:0] need=v0+v1;
    wire sb_can=sb_on && (hq_n>=need);
    assign wr_valid=own && sb_can;
    assign wr_data={v1 ? (v0 ? hq[1] : hq[0]) : 128'd0, v0 ? hq[0] : 128'd0};
    assign wr_strb={v1 ? hmask(h1i,st_hn,st_rbytes[3:0]) : 16'h0, v0 ? hmask(h0i,st_hn,st_rbytes[3:0]) : 16'h0};
    wire wfire=wr_valid && wr_ready;
    wire [2:0] pop_n=wfire ? need : 3'd0;
    wire hq_room=(hq_n-pop_n+(sr_inflight?3'd2:3'd0))<=3'd2;
    assign lr_en=st_busy && sr_lines_left!=0 && hq_room;
    assign lr_addr=sr_addr;
    // half queue next state: pop pop_n halves, then append the line read last clock
    reg [127:0] hq_nx0, hq_nx1, hq_nx2, hq_nx3, p0, p1, p2, p3; reg [2:0] hq_nn, pn;
    always @* begin
        p0=hq[0]; p1=hq[1]; p2=hq[2]; p3=hq[3]; pn=hq_n;
        if(pop_n==2) begin p0=hq[2]; p1=hq[3]; pn=hq_n-3'd2; end
        else if(pop_n==1) begin p0=hq[1]; p1=hq[2]; p2=hq[3]; pn=hq_n-3'd1; end
        hq_nx0=p0; hq_nx1=p1; hq_nx2=p2; hq_nx3=p3; hq_nn=pn;
        if(sr_inflight) begin
            case(pn)
            3'd0: begin hq_nx0=lr_data[127:0]; hq_nx1=lr_data[255:128]; end
            3'd1: begin hq_nx1=lr_data[127:0]; hq_nx2=lr_data[255:128]; end
            default: begin hq_nx2=lr_data[127:0]; hq_nx3=lr_data[255:128]; end
            endcase
            hq_nn=pn+3'd2;
        end
    end
    integer q;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            st_busy<=0; si_r<=0; si_dst<=0; si_on<=0; sr_lines_left<=0; sr_addr<=0; sr_inflight<=0;
            hq_n<=0; sb_r<=0; sb_li<=0; sb_dst<=0; sb_on<=0; wr_cmd_valid<=0; wr_cmd_addr<=0; wr_cmd_lines<=0;
            for(q=0;q<4;q=q+1) hq[q]<=0;
        end else begin
            if(st_go&&!st_busy) begin
                st_busy<=1; si_r<=0; si_dst<=st_dst; si_on<=(st_rows!=0);
                sr_lines_left<=(st_total+31)>>5; sr_addr<=st_src;   // st_total = dense local bytes of the job sr_inflight<=0; hq_n<=0;
                sb_r<=0; sb_li<=0; sb_dst<=st_dst; sb_on<=(st_rows!=0);
            end
            if(wr_cmd_valid&&wr_cmd_ready) wr_cmd_valid<=0;
            else if(si_on&&!wr_cmd_valid) begin
                wr_cmd_valid<=1; wr_cmd_addr<={si_dst[31:5],5'd0}; wr_cmd_lines<=si_lines;
                si_dst<=si_dst+st_dstr; si_r<=si_r+1'b1;
                if(si_r==st_rows-1'b1) si_on<=0;
            end
            hq[0]<=hq_nx0; hq[1]<=hq_nx1; hq[2]<=hq_nx2; hq[3]<=hq_nx3;
            // a new job starts with an empty half queue: a half left over from the
            // previous job (odd half count) must not be emitted first
            hq_n<=(st_go&&!st_busy) ? 3'd0 : hq_nn;
            sr_inflight<=lr_en;
            if(lr_en) begin sr_addr<=sr_addr+32; sr_lines_left<=sr_lines_left-1'b1; end
            if(wfire) begin
                if(sb_li==sb_lines-1'b1) begin
                    sb_li<=0; sb_dst<=sb_dst+st_dstr; sb_r<=sb_r+1'b1;
                    if(sb_r==st_rows-1'b1) sb_on<=0;
                end else sb_li<=sb_li+1'b1;
            end
            if(st_busy&&!sb_on&&!si_on&&!wr_cmd_valid&&!st_go&&sr_lines_left==0&&!sr_inflight&&!(st_go))
                st_busy<=0;
        end
    end

    // ================= layer sequencer =================
    // 32-word descriptors (reports/V5_descriptor.md). Every band quantity that would
    // need a multiply (rows x width x channels, offsets, steps) is precomputed by
    // scripts/build_descriptors.py as first / middle / last band values; the engine
    // only selects and accumulates (no multiplier, no divider).
    // Ops: 1 GEMM 1x1, 2 3x3 standard, 3 3x3 depthwise (8-channel block-diagonal
    // groups), 4 maxpool 5x5, 5 upsample 2x, 6 add, 15 skip, 0 end.
    wire [31:0] d_bands=d[11]; wire [15:0] d_nbn=d[12][15:0];
    wire [31:0] d_astep=d[13], d_cstep=d[14], d_nbk=d[15];
    // op 1 band values
    wire [31:0] p_acf=d[16], p_acl=d[17]; wire [15:0] p_bmr=d[18][15:0], p_lr=d[18][31:16];
    wire [31:0] p_scf=d[19], p_scl=d[20], p_stf=d[21], p_stl=d[22];
    // op 2/3 fields
    wire d_s2=d[0][8];
    wire [15:0] c_inps=d[4][15:0], c_R=d[4][31:16], c_outps=d[6][15:0], c_G=d[6][31:16];
    wire [7:0] c_padv=d[10][23:16];
    wire [15:0] c_Hin=d[11][15:0], c_Win=d[11][31:16], c_Cin=d[12][15:0], c_Cg=d[12][31:16];
    wire [15:0] c_Hout=d[13][15:0], c_Wout=d[13][31:16], c_Ng=d[15][15:0];
    wire [31:0] c_bands=d[14], c_wbytes=d[1];
    wire [31:0] c_cntf=d[16], c_cntm=d[17], c_cntl=d[18], c_soff1=d[19], c_sstep=d[20];
    wire [7:0] c_hbf=d[21][7:0], c_hbm=d[21][15:8], c_hbl=d[21][23:16];
    wire c_botf=d[21][24], c_botl=d[21][25];
    wire [15:0] c_bdf=d[22][15:0], c_bdl=d[22][31:16], c_smf=d[24][15:0], c_smm=d[24][31:16], c_sml=d[25][15:0];
    wire [15:0] c_stcf=d[26][15:0], c_stcm=d[26][31:16], c_stcl=d[27][15:0];
    wire [15:0] c_sttf=d[28][15:0], c_sttm=d[28][31:16], c_sttl=d[29][15:0];
    wire [31:0] c_rowb=d[23], c_ostep=d[30]; wire [15:0] c_gbt=d[31][15:0], c_gbias=d[31][31:16];
    // op 4/5/6 fields
    wire [15:0] v_C=d[2][15:0], v_W=d[2][31:16], v_ps0=d[4][15:0], v_psd=d[6][15:0];
    wire [31:0] v_s1=d[7]; wire [15:0] v_ps1=d[8][15:0], v_H=d[11][15:0], v_bands=d[11][31:16];
    wire [31:0] v_c0f=d[16], v_c0l=d[17], v_c1f=d[18], v_c1l=d[19], v_scf=d[20], v_scl=d[21], v_stf=d[22], v_stl=d[23];
    wire [15:0] v_hf=d[24][15:0], v_hl=d[24][31:16];
    wire [31:0] v_s0step=d[25], v_s1step=d[26], v_dstep=d[27];
    localparam [4:0] E_IDLE=0, E_FETCH=1, E_DEC=3, E_NB=4, E_LW=5, E_LP=6, E_LL=7, E_LL2=8,
                     E_BANDS=9, E_DRAIN=10, E_PERF=11, E_DONE=12, E_JOBWAIT=13, E_VB=15,
                     E_VLD0=16, E_VLD1=17, E_VRUN=18, E_VST=19;
    reg [4:0] es, es_next;
    reg [15:0] layer;
    reg [15:0] nb_i, nb_ch;
    reg [31:0] w_cur, p_cur, l_cur, c_cur;
    reg [31:0] ld_i, cp_i, st_i;
    reg [31:0] ld_base, st_base, c_src;
    reg a_full0, a_full1, c_full0, c_full1;
    wire [1:0] a_full={a_full1,a_full0}, c_full={c_full1,c_full0};
    reg ld_cur, st_cur, s_wait;
    reg ld_par, st_par;
    reg conv;
    reg [1:0] lph; reg l_top, l_first, l_last;
    reg [15:0] g_i; reg [31:0] g_a, g_bt, g_c, g_bias;   // group accumulators (op 3)
    reg [31:0] vb_i, v_dst_cur, v_s0_cur, v_s1_cur; reg v_lastb;
    reg [31:0] pc_total, pc_param, pc_lut, pc_sched, pc_aload, pc_store, pc_rd, pc_wr;
    reg [31:0] perf_mem [0:PERF_LAYERS*8-1];
    reg [2:0] pw_i;
    always @(posedge clk) perf_rdata<=perf_mem[perf_raddr[10:0]];   // PERF_LAYERS=256 x 8 words
    wire job_idle=!ld_busy&&!ld_go;
    wire [31:0] nbands=conv ? c_bands : d_bands;
    wire nb_last=conv || (nb_i==d_nbn-1'b1);
    wire ld_lastb=(ld_i==nbands-1'b1), cp_lastb=(cp_i==nbands-1'b1), st_lastb=(st_i==nbands-1'b1);
    // op 1 band selections
`ifdef MUT_BAND_ROW
    wire [31:0] p_acnt=(ld_lastb?p_acl:p_acf)-((d_astr==d_k)?{16'd0,d_k}:32'd1);   // mutation: band one row short
`else
    wire [31:0] p_acnt=ld_lastb?p_acl:p_acf;
`endif
    // op 2/3 band selections
    wire [31:0] c_cnt=l_first?c_cntf:(l_last?c_cntl:c_cntm);
    wire [7:0] c_hb_cp=(cp_i==0)?c_hbf:(cp_lastb?c_hbl:c_hbm);
    wire [15:0] c_sm_cp=(cp_i==0)?c_smf:(cp_lastb?c_sml:c_smm);
    wire [15:0] c_stc=(st_i==0)?c_stcf:(st_lastb?c_stcl:c_stcm);
    wire [15:0] c_stt=(st_i==0)?c_sttf:(st_lastb?c_sttl:c_sttm);
    wire c_bot=(l_first&&c_botf)||(l_last&&c_botl);
    wire [15:0] c_bdst=l_first?c_bdf:c_bdl;
    always @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            es<=E_IDLE; es_next<=E_IDLE; busy<=0; done<=0; error<=0; cur_layer<=0; run_cycles<=0; own<=0;
            layer<=0; nb_i<=0; nb_ch<=0; w_cur<=0; p_cur<=0; l_cur<=0; c_cur<=0;
            ld_i<=0; cp_i<=0; st_i<=0; ld_base<=0; st_base<=0; c_src<=0;
            a_full0<=0; a_full1<=0; c_full0<=0; c_full1<=0; ld_cur<=0; st_cur<=0; s_wait<=0; ld_par<=0; st_par<=0;
            conv<=0; lph<=0; l_top<=0; l_first<=0; l_last<=0;
            g_i<=0; g_a<=0; g_bt<=0; g_c<=0; g_bias<=0; vb_i<=0; v_dst_cur<=0; v_s0_cur<=0; v_s1_cur<=0; v_lastb<=0;
            s_start<=0;
            s_m<=0; s_n<=0; s_k<=0; s_a<=0; s_bt<=0; s_c<=0; s_astr<=0; s_bstr<=0; s_cstr<=0; s_bias<=0; s_shift<=0; s_lut<=0;
            s_im2col<=0; s_h<=0; s_w<=0; s_ch<=0; s_ow<=0; s_s2<=0; s_pstride<=0; s_padv<=0;
            v_start<=0; v_op<=0; v_src0<=0; v_src1<=0; v_dst<=0; v_h<=0; v_w<=0; v_c<=0; v_pad<=0;
            ld_go<=0; ld_kind<=0; ld_fill<=0; ld_src<=0; ld_sstr<=0; ld_dst<=0; ld_rows<=0; ld_rbytes<=0; ld_lut_lane<=0; ld_lut_tbl<=0;
            st_go<=0; st_src<=0; st_dst<=0; st_dstr<=0; st_rows<=0; st_rbytes<=0; st_total<=0; st_flat<=0;
            pc_total<=0; pc_param<=0; pc_lut<=0; pc_sched<=0; pc_aload<=0; pc_store<=0; pc_rd<=0; pc_wr<=0; pw_i<=0;
        end else begin
            done<=0; s_start<=0; v_start<=0;
            if(ld_go&&!ld_busy) ld_go<=0;   // accepted by the loader this clock
            if(st_go&&!st_busy) st_go<=0;
            if(busy) begin
                run_cycles<=run_cycles+1'b1; pc_total<=pc_total+1'b1;
                if(es==E_LW||es==E_LP||(es==E_JOBWAIT&&(es_next==E_LP||es_next==E_LL||es_next==E_BANDS)&&ld_kind==0)) pc_param<=pc_param+1'b1;
                if(es==E_LL||es==E_LL2||(es==E_JOBWAIT&&ld_kind==1)) pc_lut<=pc_lut+1'b1;
                if(s_busy||v_busy) pc_sched<=pc_sched+1'b1;
                if(ld_cur||es==E_VLD0||es==E_VLD1) pc_aload<=pc_aload+1'b1;
                if(st_busy) pc_store<=pc_store+1'b1;
                if(rd_valid&&rd_ready) pc_rd<=pc_rd+32;
                if(wr_valid&&wr_ready) pc_wr<=pc_wr+32;
                if(dma_err&&error==0) error<=8'h21;
                if(s_done&&s_error!=0&&error==0) error<=8'h30|{4'd0,s_error[3:0]};
            end
            case(es)
            E_IDLE: if(start) begin
                busy<=1; own<=1; error<=0; layer<=first_layer; run_cycles<=0; es<=E_FETCH;
            end
            E_FETCH: if(job_idle) begin
                cur_layer<=layer;
                pc_total<=0; pc_param<=0; pc_lut<=0; pc_sched<=0; pc_aload<=0; pc_store<=0; pc_rd<=0; pc_wr<=0;
                ld_go<=1; ld_kind<=2; ld_src<=desc_base+{layer,7'd0}; ld_sstr<=0; ld_rows<=1; ld_rbytes<=128; ld_dst<=0;
                es<=E_JOBWAIT; es_next<=E_DEC;
            end
            E_JOBWAIT: if(job_idle) es<=es_next;
            E_DEC: begin
                conv<=(d_op==2||d_op==3);
                if(error!=0||d_op==0) es<=E_DONE;
                else if(d_op==15) es<=E_PERF;                         // skip (host-side layer / zero-copy concat)
                else if(d_op==1) begin
                    if(d_nb==0||d_bm==0||d_m==0||d_nbn==0||d_bands==0||d_k==0||d_k[3:0]!=0) begin error<=8'h11; es<=E_DONE; end
                    else begin nb_i<=0; w_cur<=d_w; p_cur<=d_p; l_cur<=d_l; c_cur<=d_c; es<=E_NB; end
                end else if(d_op==2||d_op==3) begin
                    if(c_R==0||c_G==0||c_Win==0||c_Hin==0||c_Cg==0||c_bands==0) begin error<=8'h12; es<=E_DONE; end
                    else begin nb_i<=0; w_cur<=d_w; p_cur<=d_p; l_cur<=d_l; c_cur<=d_c; es<=E_NB; end
                end else if(d_op>=4&&d_op<=6) begin
                    if(v_bands==0||v_C==0||v_C[2:0]!=0) begin error<=8'h13; es<=E_DONE; end
                    else begin vb_i<=0; v_dst_cur<=d_c; v_s0_cur<=d_a; v_s1_cur<=v_s1; es<=E_VB; end
                end else begin error<=8'h11; es<=E_DONE; end
            end
            E_NB: begin
                nb_ch<=conv ? d_n : d_nb;        // N blocks are equal (generator assert)
                ld_i<=0; cp_i<=0; st_i<=0;
                ld_base<=d_a; st_base<=c_cur; c_src<=d_a+c_soff1; a_full0<=0; a_full1<=0;
                lph<=0; g_i<=0; g_a<=0; g_bt<=0; g_c<=0; g_bias<=0;
                es<=E_LW;
            end
            E_LW: begin
                ld_go<=1; ld_kind<=0; ld_src<=w_cur; ld_sstr<=0; ld_rows<=1;
                ld_rbytes<=((conv?c_wbytes:d_nbk)+15)&~32'd15; ld_dst<=L_W;
                es<=E_JOBWAIT; es_next<=E_LP;
            end
            E_LP: begin
                ld_go<=1; ld_kind<=0; ld_src<=p_cur; ld_sstr<=0; ld_rows<=1;
                ld_rbytes<=({nb_ch,3'd0}+15)&~32'd15; ld_dst<=L_P;
                es<=E_JOBWAIT; es_next<=d_act?E_LL:E_BANDS;
            end
            E_LL: begin
                ld_go<=1; ld_kind<=1; ld_sstr<=0; ld_rows<=1; ld_dst<=0; ld_lut_lane<=d_lut_lane; ld_lut_tbl<=0;
                if(d_lut_lane) begin ld_src<=l_cur; ld_rbytes<={nb_ch,8'd0}; es_next<=E_BANDS; end
                else begin ld_src<=d_l; ld_rbytes<=256; es_next<=E_LL2; end
                es<=E_JOBWAIT;
            end
            E_LL2: begin
                ld_go<=1; ld_kind<=1; ld_lut_lane<=0; ld_lut_tbl<=1; ld_src<=d_l; ld_rbytes<=256; ld_rows<=1;
                es<=E_JOBWAIT; es_next<=E_BANDS;
            end
            E_BANDS: begin
                // ---------- stage 1: A band load into buffer ld_i%2 ----------
                if(ld_cur && job_idle && (!conv || lph==3)) begin
                    ld_cur<=0; lph<=0; if(ld_par) a_full1<=1'b1; else a_full0<=1'b1;
                end else if(ld_cur && job_idle && conv) begin
                    // conv: top padding row (first band), data rows, bottom padding row
                    if(lph==0) begin
                        lph<=1;
                        if(l_top) begin ld_go<=1; ld_kind<=3; ld_fill<=c_padv; ld_rows<=1; ld_dst<=L_A+(ld_par?BUF:32'd0);
                                        ld_rbytes<=c_rowb[LEN_W-1:0];
`ifdef MUT_PADV
                                        ld_fill<=c_padv^8'h01;   // mutation (sim only): wrong padding value
`endif
                        end
                    end else if(lph==1) begin
                        lph<=2; ld_go<=1; ld_kind<=0; ld_dst<=L_A+(ld_par?BUF:32'd0)+(l_top?c_rowb:32'd0);
                        ld_src<=l_first?d_a:c_src;
                        if(!l_first) c_src<=c_src+c_sstep;
                        if(c_inps==c_Cin) begin ld_rows<=1; ld_rbytes<=c_cnt[LEN_W-1:0]; ld_sstr<=0; end
                        else begin ld_rows<=c_cnt[LEN_W-1:0]; ld_rbytes<={{(LEN_W-16){1'b0}},c_Cin}; ld_sstr<={16'd0,c_inps}; end
                    end else begin
                        lph<=3;
                        if(c_bot) begin
                            ld_go<=1; ld_kind<=3; ld_fill<=c_padv; ld_rows<=1; ld_rbytes<=c_rowb[LEN_W-1:0];
                            ld_dst<=L_A+(ld_par?BUF:32'd0)+{16'd0,c_bdst};
                        end
                    end
                end else if(!ld_cur && job_idle && ld_i<nbands && !a_full[ld_i[0]]) begin
                    ld_cur<=1; ld_par<=ld_i[0]; ld_i<=ld_i+1'b1;
                    if(conv) begin
                        lph<=0; l_top<=(ld_i==0); l_first<=(ld_i==0); l_last<=ld_lastb;
                    end else begin
                        ld_go<=1; ld_kind<=0; ld_src<=ld_base; ld_sstr<={16'd0,d_astr};
                        ld_dst<=L_A+(ld_i[0]?BUF:32'd0);
                        // dense input (a_stride==K): the whole band is one contiguous command
                        if(d_astr==d_k) begin ld_rows<=1; ld_rbytes<=p_acnt[LEN_W-1:0]; end
                        else begin ld_rows<=p_acnt[LEN_W-1:0]; ld_rbytes<={{(LEN_W-16){1'b0}},d_k}; end
                        ld_base<=ld_base+d_astep;
                        lph<=3;
                    end
                end
                // ---------- stage 2: GEMM task(s) on band cp_i ----------
                if(!s_wait && cp_i<nbands && a_full[cp_i[0]] && !c_full[cp_i[0]] && !s_busy) begin
                    s_start<=1; s_wait<=1; s_shift<=d_shift; s_lut<=d_act; s_k<={16'd0,d_k}; s_bstr<={16'd0,d_k};
                    if(conv) begin
                        s_im2col<=1; s_m<={16'd0,c_sm_cp}; s_n<={16'd0,c_Ng};
                        s_a<=L_A+(cp_i[0]?BUF:32'd0)+g_a; s_astr<={16'd0,d_k};
                        s_bt<=L_W+g_bt; s_c<=L_C+(cp_i[0]?BUF:32'd0)+g_c; s_cstr<={16'd0,d_n};
                        s_bias<=L_P+g_bias;
                        s_h<=c_hb_cp; s_w<=c_Win[7:0]; s_ch<=c_Cg[7:0]; s_ow<=c_Wout[7:0]; s_s2<=d_s2;
                        s_pstride<=c_Cin; s_padv<=c_padv;
`ifdef MUT_PADV
                        s_padv<=c_padv^8'h01;                // mutation (sim only): wrong padding value
`endif
                    end else begin
                        s_im2col<=0; s_m<={16'd0,cp_lastb?p_lr:p_bmr}; s_n<={16'd0,nb_ch};
                        s_a<=L_A+(cp_i[0]?BUF:32'd0); s_astr<={16'd0,d_k};
                        s_bt<=L_W; s_c<=L_C+(cp_i[0]?BUF:32'd0); s_cstr<={16'd0,nb_ch}; s_bias<=L_P;
                    end
                end
                if(s_wait && s_done) begin
                    s_wait<=0;
                    if(conv && g_i!=c_G-1'b1) begin
                        // next 8-channel group of the same band (depthwise)
                        g_i<=g_i+1'b1; g_a<=g_a+((d_op==3)?32'd8:32'd0); g_bt<=g_bt+c_gbt; g_c<=g_c+c_Ng; g_bias<=g_bias+c_gbias;
                    end else begin
                        g_i<=0; g_a<=0; g_bt<=0; g_c<=0; g_bias<=0;
                        if(cp_i[0]) begin a_full1<=1'b0; c_full1<=1'b1; end else begin a_full0<=1'b0; c_full0<=1'b1; end
                        cp_i<=cp_i+1'b1;
                    end
                end
                // ---------- stage 3: store band st_i ----------
                if(st_cur && !st_go && !st_busy) begin
                    st_cur<=0; if(st_par) c_full1<=1'b0; else c_full0<=1'b0; st_i<=st_i+1'b1;
                    st_base<=st_base+(conv?c_ostep:d_cstep);
                end else if(!st_cur && !st_busy && st_i<cp_i && c_full[st_i[0]]) begin
                    st_go<=1; st_src<=L_C+(st_i[0]?BUF:32'd0);
`ifdef MUT_CONCAT_OFF
                    st_dst<=st_base+(d_cflat?32'd0:32'd16);   // mutation: slice offset off by one 16-channel group
`else
                    st_dst<=st_base;
`endif
                    st_dstr<=conv?{16'd0,c_outps}:{16'd0,d_cstr}; st_flat<=d_cflat;
                    if(conv) begin
                        st_rows<=d_cflat?1:{{(LEN_W-16){1'b0}},c_stc};
                        st_rbytes<=d_cflat?{{(LEN_W-16){1'b0}},c_stc}:{{(LEN_W-16){1'b0}},d_n};
                        st_total<={{(LEN_W-16){1'b0}},c_stt};
                    end else begin
                        st_rows<=d_cflat?1:(st_lastb?p_scl[LEN_W-1:0]:p_scf[LEN_W-1:0]);
                        st_rbytes<=d_cflat?(st_lastb?p_scl[LEN_W-1:0]:p_scf[LEN_W-1:0]):{{(LEN_W-16){1'b0}},nb_ch};
                        st_total<=st_lastb?p_stl[LEN_W-1:0]:p_stf[LEN_W-1:0];
                    end
                    st_cur<=1; st_par<=st_i[0];
                end
                if(error!=0) es<=E_DRAIN;
                else if(st_i==nbands && !st_cur) begin
                    if(!nb_last) begin
                        nb_i<=nb_i+1'b1; w_cur<=w_cur+d_nbk;
                        p_cur<=p_cur+{nb_ch,3'd0}; l_cur<=l_cur+{nb_ch,8'd0}; c_cur<=c_cur+nb_ch;
                        es<=E_NB;
                    end else es<=E_DRAIN;
                end
            end
            // ---------- vector ops: load src0 [, src1], run, store; one band at a time ----------
            E_VB: begin
                if(vb_i==v_bands) es<=E_DRAIN;
                else if(job_idle && !st_busy && !st_go) begin v_lastb<=(vb_i==v_bands-1'b1); es<=E_VLD0; end
            end
            E_VLD0: begin
                ld_go<=1; ld_kind<=0; ld_src<=v_s0_cur; ld_dst<=L_A;
                if(v_ps0==v_C) begin ld_rows<=1; ld_rbytes<=(v_lastb?v_c0l:v_c0f); ld_sstr<=0; end
                else begin ld_rows<=(v_lastb?v_c0l:v_c0f); ld_rbytes<={{(LEN_W-16){1'b0}},v_C}; ld_sstr<={16'd0,v_ps0}; end
                es<=E_JOBWAIT; es_next<=(d_op==6)?E_VLD1:E_VRUN;
            end
            E_VLD1: begin
                ld_go<=1; ld_kind<=0; ld_src<=v_s1_cur; ld_dst<=L_A+BUF;
                if(v_ps1==v_C) begin ld_rows<=1; ld_rbytes<=(v_lastb?v_c1l:v_c1f); ld_sstr<=0; end
                else begin ld_rows<=(v_lastb?v_c1l:v_c1f); ld_rbytes<={{(LEN_W-16){1'b0}},v_C}; ld_sstr<={16'd0,v_ps1}; end
                es<=E_JOBWAIT; es_next<=E_VRUN;
            end
            E_VRUN: begin
                if(!v_busy && !v_start && !s_wait) begin
                    v_start<=1; s_wait<=1; v_op<=(d_op==4)?2'd0:(d_op==5)?2'd1:2'd2;
                    v_src0<=L_A; v_src1<=L_A+BUF; v_dst<=L_C; v_h<=v_lastb?v_hl:v_hf; v_w<=v_W; v_c<=v_C; v_pad<=c_padv;
`ifdef MUT_MAXPOOL_PAD0
                    v_pad<=8'd0;                         // mutation (sim only): maxpool padding 0
`endif
                end
                if(s_wait && v_done) begin s_wait<=0; es<=E_VST; end
            end
            E_VST: begin
                st_go<=1; st_src<=L_C; st_dst<=v_dst_cur; st_dstr<={16'd0,v_psd}; st_flat<=(v_psd==v_C);
                st_rows<=(v_psd==v_C)?1:(v_lastb?v_scl:v_scf);
                st_rbytes<=(v_psd==v_C)?(v_lastb?v_scl:v_scf):{{(LEN_W-16){1'b0}},v_C};
                st_total<=v_lastb?v_stl:v_stf;
                vb_i<=vb_i+1'b1; v_dst_cur<=v_dst_cur+v_dstep; v_s0_cur<=v_s0_cur+v_s0step; v_s1_cur<=v_s1_cur+v_s1step;
                es<=E_VB;
            end
            E_DRAIN: if(!st_busy && !st_go && wr_idle && rd_idle && job_idle && !s_busy && !s_wait && !v_busy) begin
                pw_i<=0; es<=E_PERF;
            end
            E_PERF: begin
                perf_mem[{layer[7:0],pw_i}]<=(pw_i==0)?pc_total:(pw_i==1)?pc_param:(pw_i==2)?pc_lut:(pw_i==3)?pc_sched:
                                            (pw_i==4)?pc_aload:(pw_i==5)?pc_store:(pw_i==6)?pc_rd:pc_wr;
                pw_i<=pw_i+1'b1;
                if(pw_i==7) begin
                    if(error!=0||layer==stop_after) es<=E_DONE;
                    else begin layer<=layer+1'b1; es<=E_FETCH; end
                end
            end
            E_DONE: if(!st_busy && wr_idle && rd_idle && job_idle && !s_busy && !v_busy) begin
                busy<=0; own<=0; done<=1; es<=E_IDLE;
            end
            default: es<=E_IDLE;
            endcase
        end
    end
endmodule
