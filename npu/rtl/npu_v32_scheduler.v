`timescale 1ns/1ps
// V3.2 S0: local CNN operand/feature path; shared AXI DMA retains logits.
// Autonomous two-slot producer/consumer. Operand banks are independently tagged
// and reference protected; C is retained until all external K slices complete.
module npu_v32_scheduler #(
    parameter P=4, P_ROWS=P, P_COLS=P, MULT_W=20,
    parameter MAX_TILE=16, MAX_K=256, LEGACY_MAX_K=64, K_BLOCK=16, MAX_DIM=256,
    parameter MAX_TOTAL_K=4096, ENABLE_REUSE=1, ENABLE_OVERLAP=1,
    parameter ENABLE_STREAM_IM2COL=1,
    parameter ENABLE_WIDE_B=0, ENABLE_WIDE_A=0, ENABLE_WIDE_A_L0=0,
    parameter ENABLE_OUT_PIPE=0, ENABLE_TILE_PIPE=0, ENABLE_WIDE_FEED=0,
    // V4 (Transformer) extensions; 0 = V3.3 circuit unchanged.
    //   local windows 0x4_0000/0x5_0000 (v4_local_mem), per-row bias (vT GEMM),
    //   output LUT after requant (golden activation_lut after ff1).
    parameter ENABLE_V4=0,
    // V4.1 H1: overlap output write-back with the next tile's compute (C set
    // ping-pong), byte-wide->word-wide bias load, bias prefetch during compute.
    // Only for local INT8 output tasks; 0 = circuit unchanged.
    parameter ENABLE_OWAIT_OVERLAP=0,
    // V4.1 H2: residual fused into the output pipe (cfg_res_dst!=0). The pipe
    // reads the second operand through the local read port with priority; the
    // local DMA holds its issue for that clock. 0 = circuit unchanged.
    parameter ENABLE_RESID_FUSE=0,
    // V5 (YOLOX): local windows 0x6_0000 (INT8 output) and 0x7_0000 in addition
    // to the V4 ones; per-output-channel requant multiplier (cfg_pc_mult: the
    // bias table holds {bias, mult} pairs, 8 bytes per channel, fetched on the
    // existing bias path); output LUT is a writable RAM per lane (v32_output_pipe).
    // 0 = circuit unchanged.
    parameter ENABLE_V5=0
) (
    input wire clk,rst_n,start,cancel,
    input wire opt_enable,
    input wire [31:0] cfg_m,cfg_n,cfg_k,cfg_a_base,cfg_bt_base,cfg_c_base,
    input wire [31:0] cfg_a_stride,cfg_bt_stride,cfg_c_stride,
    input wire [31:0] cfg_tile_m,cfg_tile_n,cfg_timeout_cycles,
    // Optional CNN modes; INT32 GEMM with all mode bits zero is unchanged.
    input wire cfg_im2col,cfg_out_int8,cfg_bias_enable,cfg_relu,
    input wire [7:0] cfg_height,cfg_width,cfg_channels,cfg_out_width,
    input wire [1:0] cfg_kernel,cfg_stride,cfg_pad,
    input wire [31:0] cfg_bias_base,cfg_mult,
    input wire [4:0] cfg_shift,
    input wire [31:0] cfg_res_src,cfg_res_dst,
    input wire cfg_bias_row,cfg_out_lut,
    input wire cfg_pc_mult,
    input wire [15:0] cfg_pstride, input wire [1:0] cfg_pad_y, input wire [7:0] cfg_pad_value,
    input wire lut_we,input wire [8:0] lut_addr,input wire [P_COLS-1:0] lut_lane_mask,input wire [7:0] lut_wdata,
    output wire lm_rd_en,output wire [31:0] lm_rd_addr,input wire [7:0] lm_rd_data,
    input wire [P_COLS*8-1:0] lm_rd_word,
    output wire lm_wr_en,output wire [31:0] lm_wr_addr,output wire [7:0] lm_wr_data,
    output wire lm_out_valid,input wire lm_out_ready,
    output wire [31:0] lm_out_addr,
    output wire [P_COLS*8-1:0] lm_out_data,
    output wire [P_COLS-1:0] lm_out_strb,
    output reg [31:0] perf_pe_active,perf_a_wait,perf_b_wait,perf_out_wait,
    output reg [31:0] perf_local_words,
    output reg [31:0] perf_ddr_cmds,perf_local_cmds,perf_ddr_bytes,perf_local_bytes,
    output reg busy,done,
    output reg [7:0] error_code,
    output reg [31:0] perf_total,perf_load,perf_compute,perf_store,
    output reg [31:0] perf_overlap,perf_wait,perf_read_bytes,perf_write_bytes,
    output reg [31:0] perf_reuse_a_bytes,perf_reuse_b_bytes,perf_tiles,perf_k_tiles,
    output wire [31:0] m_axi_araddr,
    output wire [7:0] m_axi_arlen, output wire [2:0] m_axi_arsize,
    output wire [1:0] m_axi_arburst,
    output wire m_axi_arvalid,input wire m_axi_arready,
    input wire [31:0] m_axi_rdata,input wire [1:0] m_axi_rresp,
    input wire m_axi_rlast,m_axi_rvalid,output wire m_axi_rready,
    output wire [31:0] m_axi_awaddr,
    output wire [7:0] m_axi_awlen,output wire [2:0] m_axi_awsize,
    output wire [1:0] m_axi_awburst,
    output wire m_axi_awvalid,input wire m_axi_awready,
    output wire [31:0] m_axi_wdata,output wire [3:0] m_axi_wstrb,
    output wire m_axi_wlast,m_axi_wvalid,input wire m_axi_wready,
    input wire [1:0] m_axi_bresp,input wire m_axi_bvalid,output wire m_axi_bready
);
    localparam IDLE=0,RUN=1,DRAIN=2,FINISH=3;
    localparam FREE=0,LOADING=1,READY=2,COMPUTING=3;
    localparam PI=0,PA_CMD=1,PA_WAIT=2,PB_CMD=3,PB_WAIT=4,PCOMMIT=5,PA_AG_START=6,PA_AG_WAIT=7,PA_ZERO=8;
    localparam CI=0,CSTART=1,CWAIT=2,CADDR=3,CDELAY=4,CCAPTURE=5,CCMD=6,CSEND=7,CBIAS_CMD=8,CBIAS_WAIT=9,CQWAIT=10,
               CPIPESTART=11,CPIPEWAIT=12,CBPF=13,CDRAIN=14;
    localparam TIW=(MAX_TILE<=1)?1:$clog2(MAX_TILE);
    localparam ROW_COUNT_W=(MAX_TILE<2)?1:$clog2(MAX_TILE+1);
    localparam K_COUNT_W=(MAX_K<2)?1:$clog2(MAX_K+1);
    reg [1:0] state;
    reg [3:0] pstate;
    reg [3:0] cstate;
    reg [31:0] m,n,k,ab,bb,cb,astr,bstr,cstr,tm,tn,deadline;
    reg [31:0] pr,pc,pk,load_row,load_index,out_row,out_col,out_byte;
    reg [31:0] output_addr_q;
    reg ps,cs,producer_done;
    reg [1:0] slot_state[0:1];
    reg [31:0] sr[0:1],sc[0:1],sk[0:1],sm[0:1],sn[0:1],sd[0:1];
    reg sa[0:1],sb[0:1];
    reg av[0:1],bv[0:1];
    reg opt_run;
    reg conv_mode,quant_mode,bias_enable,relu_mode;
    reg bias_row_mode,out_lut_mode;
    reg [31:0] ar_tag[0:1],ak_tag[0:1],am_tag[0:1],ad_tag[0:1];
    reg [31:0] bc_tag[0:1],bk_tag[0:1],bn_tag[0:1],bd_tag[0:1];
    // One word write per result. DMA selects little-endian bytes afterwards;
    // quantized rows use the low byte of each word.
    reg [31:0] output_words[0:MAX_TILE-1];
    wire [31:0] pm=(m-pr<tm)?m-pr:tm;
    // FC tail-first scheduling lowers the initial B-fill latency. Subsequent
    // groups are full P_COLS groups, so their load can overlap current MACs.
    // The remainder is by a parameter constant, not a run-time divider.
    wire fc_tail_first=ENABLE_WIDE_B && opt_run && ENABLE_TILE_PIPE &&
        !conv_mode && m==1 && tn==P_COLS && pc==0 && n%P_COLS!=0;
    wire [31:0] pn=fc_tail_first?(n%P_COLS):((n-pc<tn)?n-pc:tn);
    // Storage uses physical MAX_K in both paths.  Only the logical slice
    // limit changes: KEY0 retains the board-proven K slicing and cycles.
    wire tile_pipe_run=ENABLE_TILE_PIPE && opt_run;
    localparam LEGACY_K_LIMIT=(LEGACY_MAX_K<MAX_K)?LEGACY_MAX_K:MAX_K;
    wire [31:0] slice_limit=tile_pipe_run?MAX_K:LEGACY_K_LIMIT;
    wire [31:0] pd=(k-pk<slice_limit)?k-pk:slice_limit;
    wire other_used=(slot_state[!ps]!=FREE);
    wire a0_free=!other_used || sa[!ps]!=0;
    wire a1_free=!other_used || sa[!ps]!=1;
    wire b0_free=!other_used || sb[!ps]!=0;
    wire b1_free=!other_used || sb[!ps]!=1;
    wire ah0=ENABLE_REUSE && av[0] && ar_tag[0]==pr && ak_tag[0]==pk && am_tag[0]==pm && ad_tag[0]==pd;
    wire ah1=ENABLE_REUSE && av[1] && ar_tag[1]==pr && ak_tag[1]==pk && am_tag[1]==pm && ad_tag[1]==pd;
    wire bh0=ENABLE_REUSE && bv[0] && bc_tag[0]==pc && bk_tag[0]==pk && bn_tag[0]==pn && bd_tag[0]==pd;
    wire bh1=ENABLE_REUSE && bv[1] && bc_tag[1]==pc && bk_tag[1]==pk && bn_tag[1]==pn && bd_tag[1]==pd;
    wire ah=ah0||ah1,bh=bh0||bh1;
    wire choose_a=ah ? !ah0 : !a0_free;
    wire choose_b=bh ? !bh0 : !b0_free;
    reg b_hit;
    reg bias_cached;
    reg a_range_local,b_range_local,bias_range_local,a_tile_range_local;
`ifndef SYNTHESIS
    reg [63:0] a_source_end,b_source_end;
`endif
    reg load_batch;
    reg [31:0] bias_col_tag,bias_count_tag;
    wire local_output=ENABLE_OUT_PIPE && opt_run && quant_mode &&
        (cb[31:12]==20'h30 || cb[31:12]==20'h31 || (ENABLE_V4 && cb[31:16]==16'h5) || (ENABLE_V5 && cb[31:16]==16'h6));
    // V4.1 H1 state: C set written by the core, C set read by the output pipe,
    // bias prefetch (0 idle, 1 command, 2 data).
    wire ovl=ENABLE_OWAIT_OVERLAP && local_output;
    reg c_wsel,pipe_rsel;
    reg [1:0] bpf;
    wire pipe_busy;
    reg [31:0] res_src_r,res_dst_r;
    reg res_on;
    wire pipe_res_rd;
    wire [31:0] pipe_res_addr;
    wire ldma_rd_en;
    wire [31:0] ldma_rd_addr;
    assign lm_rd_en=ldma_rd_en || (ENABLE_RESID_FUSE && pipe_res_rd);
    assign lm_rd_addr=(ENABLE_RESID_FUSE && pipe_res_rd) ? pipe_res_addr : ldma_rd_addr;
    wire bias_hit=ENABLE_OUT_PIPE && opt_run && bias_cached &&
        (bias_row_mode ? (bias_col_tag==sr[cs] && bias_count_tag==sm[cs]) :
                         (bias_col_tag==sc[cs] && bias_count_tag==sn[cs]));
    wire [7:0] output_byte=quant_mode ? output_words[out_byte[TIW-1:0]][7:0] :
      output_words[out_byte[TIW+1:2]][out_byte[1:0]*8+:8];
    reg [7:0] ih,iw,ic,ow;
    reg [1:0] kernel,stride,pad;
    reg [31:0] bias_base,qmult,segment_address,segment_count,segment_end;
    reg [4:0] qshift;
    reg [31:0] tile_bias[0:MAX_TILE-1];
    reg [31:0] tile_mult[0:MAX_TILE-1];
    reg pcm;              // V5: bias table holds {bias,mult} pairs
    reg [15:0] v5_pstr; reg [1:0] v5_pady; reg [7:0] v5_padv;
    wire [1:0] bias_sh=(ENABLE_V5 && pcm)?2'd3:2'd2;
    reg [31:0] bias_byte_index;
    reg owner_bias;
    wire ag_done,ag_zero;
    wire [31:0] ag_address;
    wire [15:0] ag_count;
    wire [15:0] ag_row=(sr[ps]+load_row);
    wire [15:0] ag_k=(sk[ps]+load_index);
    wire [15:0] ag_remaining=sd[ps]-load_index;
    // Set ENABLE_STREAM_IM2COL=0 to retain the original V3.1 segmented
    // on-chip path for a cycle-for-cycle performance comparison.
    wire stream_a=ENABLE_STREAM_IM2COL && conv_mode;
    v32_im2col_addr address_generator(
      .clk(clk),.rst_n(rst_n),.start(state==RUN && pstate==PA_AG_START),
      .clear(state==IDLE && start),.opt_en(1'b1),
      .base(ab),.row_index(ag_row),.k_index(ag_k),.remaining(ag_remaining),
      .height(ih),.width(iw),.channels(ic),.out_width(ow),.kernel(kernel),.stride(stride),.pad(pad),
      .busy(),.done(ag_done),.zero_pad(ag_zero),.address(ag_address),.count(ag_count));
    wire [31:0] host_rdata;
    wire stopping;
    wire qvalid;
    wire [7:0] qdata;
    wire [31:0] qraw;
    wire [31:0] bias_value=bias_enable?tile_bias[bias_row_mode?out_row[TIW-1:0]:out_col[TIW-1:0]]:32'd0;
    v32_requant #(.MULT_W(MULT_W)) postprocess(.clk(clk),.rst_n(rst_n),.clear(stopping),.in_valid(state==RUN && cstate==CCAPTURE),
      .acc(host_rdata),.bias(bias_value),.mult(qmult),.shift(qshift),.relu(relu_mode),
      .out_valid(qvalid),.quantized(qdata),.raw(qraw));
    wire dma_busy,dma_done,dma_cmd_ready,rd_valid,rd_last,wr_ready;
    wire [3:0] dma_error,core_error;
    wire [7:0] rd_data;
    wire core_busy,core_done;
    // owner is latched per complete DMA command; no channel-level interleave.
    reg owner_write;
    wire timeout_now=busy && state==RUN && deadline!=0 && perf_total>=deadline-1;
    wire detected_error=dma_done && dma_error!=0;
    wire core_failed=cstate==CWAIT && core_done && core_error!=0;
    assign stopping=state==DRAIN || (state==RUN && (cancel || timeout_now || detected_error || core_failed));
    wire store_pending=cstate>=CADDR;
    wire read_request=(pstate==PA_CMD || pstate==PB_CMD) && (!store_pending || local_output);
    wire write_request=cstate==CCMD;
    wire bias_request=cstate==CBIAS_CMD || (ENABLE_OWAIT_OVERLAP && bpf==2'd1);
    wire cmd_valid=state==RUN && !stopping && (write_request || bias_request || read_request);
    wire cmd_write=write_request;
    wire [31:0] output_bytes=quant_mode?sn[cs]:(sn[cs]*4);
    wire tile_a=tile_pipe_run && pstate==PA_CMD && !cmd_write && !bias_request &&
        a_tile_range_local && (!conv_mode || (stream_a && sk[ps]==0 && sd[ps]==k));
    wire tile_b=tile_pipe_run && pstate==PB_CMD && !cmd_write && !bias_request && b_range_local;
    wire tile_cmd=tile_a || tile_b;
    // This exact geometry is contiguous NHWC; astr is irrelevant in CNN mode.
    wire tile_linear_cnn=tile_a && conv_mode && kernel==1 && stride==1 && pad==0 && ow==iw;
    wire stream_cmd=stream_a && pstate==PA_CMD && !cmd_write && !bias_request && !tile_linear_cnn;
    wire [31:0] tile_rows=tile_a?sm[ps]:sn[ps];
    wire [31:0] tile_src_stride=tile_a?(tile_linear_cnn?{24'd0,ic}:astr):bstr;
    wire [ROW_COUNT_W+K_COUNT_W-1:0] tile_byte_count=tile_rows[ROW_COUNT_W-1:0]*sd[ps][K_COUNT_W-1:0];
    wire [31:0] tile_bytes=tile_byte_count;
    // CADDR precedes every write command, including each subsequent output
    // row.  Register the DDR address there so AXI command validation does not
    // include the row multiply/add path in the same clock period.
    wire [31:0] output_addr=cb+(sr[cs]+out_row)*cstr+sc[cs]*(quant_mode?1:4);
    wire [31:0] cmd_addr=cmd_write ? output_addr_q :
      bias_request ? bias_base+((bias_row_mode?sr[cs]:sc[cs])<<bias_sh) :
      (pstate==PA_CMD ? (tile_linear_cnn?ab+sr[ps]*{24'd0,ic}:
        stream_cmd?ab:conv_mode?segment_address:ab+(sr[ps]+load_row)*astr+sk[ps]) : bb+(sc[ps]+load_row)*bstr+sk[ps]);
    wire [31:0] cmd_bytes=cmd_write ? output_bytes : bias_request ? ((bias_row_mode?sm[cs]:sn[cs])<<bias_sh) :
      tile_cmd ? tile_bytes : (pstate==PA_CMD && conv_mode && !stream_cmd ? segment_count : sd[ps]);
    wire read_active=dma_busy && !owner_write && !owner_bias;
    wire padding_write=state==RUN && pstate==PA_ZERO && !stopping;
    wire host_we=state==RUN && !stopping && ((rd_valid && read_active)||padding_write);
    wire [1:0] host_sel=host_we ? ((pstate==PA_WAIT || padding_write) ? 0 : 1) : 2;
    wire host_buffer=(pstate==PA_WAIT || padding_write) ? sa[ps] : sb[ps];
    wire [31:0] host_index=host_we ? load_row*MAX_K+load_index : out_row*MAX_TILE+out_col;
    // All descriptor addresses are byte addresses. Reject wrap and output/input
    // alias envelopes before issuing anything; A and BT may alias each other.
`ifdef V5_LEAN
    // V5_LEAN (SoC build only): every V5 command is local (the scheduler's DDR port is tied off and
    // v5_npu stops the simulation on any DDR command). Routing therefore only proves the region of each
    // base address; whole-tensor envelopes, aliasing and geometry are proven by build_descriptors.py and
    // by simulation. The full envelopes are still computed for the simulation-only assertions.
    wire [63:0] a_end={32'b0,cfg_a_base}+64'd1;
    wire [63:0] b_end={32'b0,cfg_bt_base}+64'd1;
    wire [63:0] c_end={32'b0,cfg_c_base}+64'd1;
    wire [63:0] bias_end={32'b0,cfg_bias_base}+64'd1;
`ifndef SYNTHESIS
    wire [63:0] a_end_full={32'b0,cfg_a_base}+(cfg_im2col ? ({56'd0,cfg_height}*cfg_width*((ENABLE_V5)?cfg_pstride:{8'd0,cfg_channels})) : (({32'b0,cfg_m}-1)*cfg_a_stride+cfg_k));
    wire [63:0] b_end_full={32'b0,cfg_bt_base}+({32'b0,cfg_n}-1)*cfg_bt_stride+cfg_k;
`endif
`else
    wire [63:0] a_end={32'b0,cfg_a_base}+(cfg_im2col ? ({56'd0,cfg_height}*cfg_width*((ENABLE_V5)?cfg_pstride:{8'd0,cfg_channels})) : (({32'b0,cfg_m}-1)*cfg_a_stride+cfg_k));
    wire [63:0] b_end={32'b0,cfg_bt_base}+({32'b0,cfg_n}-1)*cfg_bt_stride+cfg_k;
    wire [63:0] c_end={32'b0,cfg_c_base}+({32'b0,cfg_m}-1)*cfg_c_stride+{32'b0,cfg_n}*(cfg_out_int8?1:4);
    wire [63:0] bias_end={32'b0,cfg_bias_base}+({32'b0,(ENABLE_V4 && cfg_bias_row)?cfg_m:cfg_n}<<((ENABLE_V5 && cfg_pc_mult)?3:2));
`endif
    // Prove the entire descriptor envelope at START. Optimized read commands
    // can then register address/length and the route together; the baseline
    // and every unproved/DDR command retain the two-stage range check.
    function local_envelope;
        input [31:0] first;
        input [63:0] end_exclusive;
        reg [63:0] last;
        begin
            last=end_exclusive-1'b1;
            local_envelope=end_exclusive>{32'd0,first} && end_exclusive<=64'h100000000 &&
                ((first[31:14]==18'h4 && last[31:14]==18'h4) ||
                 (first[31:13]==19'd16 && last[31:13]==19'd16) ||
                 (first[31:12]==20'h30 && last[31:12]==20'h30) ||
                 (first[31:12]==20'h31 && last[31:12]==20'h31) ||
                 (ENABLE_V4 && (first[31:16]==16'h4 || first[31:16]==16'h5) && last[31:16]==first[31:16]) ||
                 (ENABLE_V5 && (first[31:16]==16'h6 || first[31:16]==16'h7) && last[31:16]==first[31:16]));
        end
    endfunction
    // im2col commands carry the A base and a logical K length, even when
    // padding makes the physical input smaller. Prove that original command
    // envelope as well, so the fast route equals the old routing decision.
    wire [31:0] cfg_slice_limit=(ENABLE_TILE_PIPE && opt_enable)?MAX_K:LEGACY_K_LIMIT;
    wire [63:0] a_command_end={32'd0,cfg_a_base}+
        {32'd0,((cfg_k<cfg_slice_limit)?cfg_k:cfg_slice_limit)};
    // Kernel 1/3, stride 1/2: derive the descriptor geometry with addition,
    // subtraction and a fixed shift only (no divider in the hardware path).
    // Nine bits retain H/W + 2*pad up to 261; 18 bits retain the output area.
    wire [8:0] padded_h={1'b0,cfg_height}+{6'd0,(ENABLE_V5?cfg_pad_y:cfg_pad),1'b0};
    wire [8:0] padded_w={1'b0,cfg_width}+{6'd0,cfg_pad,1'b0};
    wire [8:0] span_h=padded_h-{7'd0,cfg_kernel};
    wire [8:0] span_w=padded_w-{7'd0,cfg_kernel};
    wire [8:0] expected_oh=(cfg_stride==2 ? (span_h>>1) : span_h)+9'd1;
    wire [8:0] expected_ow=(cfg_stride==2 ? (span_w>>1) : span_w)+9'd1;
    wire [17:0] expected_m=expected_oh*expected_ow;
    wire [3:0] kernel_area=cfg_kernel*cfg_kernel;
    wire [11:0] expected_k=kernel_area*cfg_channels;
    wire invalid_cnn_geometry=cfg_height==0 || cfg_width==0 || cfg_channels==0 ||
      cfg_out_width==0 || (cfg_kernel!=1 && cfg_kernel!=3) || (cfg_stride!=1 && cfg_stride!=2) ||
      padded_h<{7'd0,cfg_kernel} || padded_w<{7'd0,cfg_kernel} ||
      {1'b0,cfg_out_width}!=expected_ow || cfg_m!={14'd0,expected_m} || cfg_k!={20'd0,expected_k};
    wire mult_fits=cfg_mult=={{(32-MULT_W){1'b0}},cfg_mult[MULT_W-1:0]};
    wire invalid_local_output=ENABLE_OUT_PIPE && opt_enable && cfg_out_int8 &&
        (cfg_c_base[31:12]==20'h30 || cfg_c_base[31:12]==20'h31 || (ENABLE_V4 && cfg_c_base[31:16]==16'h5) || (ENABLE_V5 && cfg_c_base[31:16]==16'h6)) &&
        !local_envelope(cfg_c_base,c_end);
`ifdef V5_LEAN
    wire invalid=cfg_m==0 || cfg_n==0 || cfg_k==0 || cfg_m>MAX_DIM || cfg_n>MAX_DIM || cfg_k>MAX_K ||
      cfg_tile_m==0 || cfg_tile_n==0 || cfg_tile_m>MAX_TILE || cfg_tile_n>MAX_TILE;
`else
    wire invalid=invalid_local_output || (cfg_out_int8 && !mult_fits) || cfg_m==0 || cfg_n==0 || cfg_k==0 || cfg_m>MAX_DIM || cfg_n>MAX_DIM ||
      cfg_k>MAX_TOTAL_K || (ENABLE_TILE_PIPE && opt_enable && cfg_k>MAX_K) ||
      cfg_tile_m==0 || cfg_tile_n==0 || cfg_tile_m>MAX_TILE || cfg_tile_n>MAX_TILE ||
      (!cfg_im2col && cfg_a_stride<cfg_k) || cfg_bt_stride<cfg_k || {32'b0,cfg_c_stride}<{32'b0,cfg_n}*(cfg_out_int8?1:4) ||
      (cfg_im2col && invalid_cnn_geometry) ||
      (cfg_bias_enable && (bias_end>64'h100000000 ||
        ({32'b0,cfg_c_base}<bias_end && {32'b0,cfg_bias_base}<c_end))) ||
      a_end>64'h100000000 || b_end>64'h100000000 || c_end>64'h100000000 ||
      ({32'b0,cfg_c_base}<a_end && {32'b0,cfg_a_base}<c_end) ||
      ({32'b0,cfg_c_base}<b_end && {32'b0,cfg_bt_base}<c_end);
`endif

    // ---- V3.1 command routing ----
    // The local route is deliberately a two-stage request: address/length
    // arithmetic, then the whole-range SRAM check.  The previous combinational
    // sr -> cmd_addr -> cmd_last -> ldma enable path missed 93.75 MHz timing.
    reg [1:0] cmd_phase;
    reg [31:0] cmd_addr_q,cmd_bytes_q;
    reg [15:0] cmd_row_q,cmd_k_q;
    reg [1:0] cmd_kind_q;
    reg cmd_local_q,cmd_stream_q,cmd_fast_q;
    reg cmd_tile_q;
    reg [ROW_COUNT_W-1:0] cmd_rows_q;
    reg [K_COUNT_W-1:0] cmd_row_bytes_q;
    reg [31:0] cmd_src_stride_q;
`ifndef SYNTHESIS
    reg [31:0] cmd_physical_first_q;
    reg [63:0] cmd_physical_end_q;
`endif
    wire [1:0] request_kind=cmd_write ? 2'd2 : bias_request ? 2'd1 : 2'd0;
    wire pending_match=cmd_valid && request_kind==cmd_kind_q;
    wire fast_local_read=ENABLE_OUT_PIPE && opt_run && !cmd_write &&
        (bias_request?bias_range_local:(pstate==PA_CMD?a_range_local:b_range_local));
    wire [32:0] staged_last={1'b0,cmd_addr_q}+{1'b0,cmd_bytes_q}-33'd1;
    wire staged_in_sram=!staged_last[32] &&
      ((cmd_addr_q[31:14]==18'h4 && staged_last[31:14]==18'h4) ||
       (cmd_addr_q[31:13]==19'd16 && staged_last[31:13]==19'd16) ||
       (cmd_addr_q[31:12]==20'h30 && staged_last[31:12]==20'h30) ||
       (cmd_addr_q[31:12]==20'h31 && staged_last[31:12]==20'h31) ||
       (ENABLE_V4 && (cmd_addr_q[31:16]==16'h4 || cmd_addr_q[31:16]==16'h5) && staged_last[31:16]==cmd_addr_q[31:16]) ||
       (ENABLE_V5 && (cmd_addr_q[31:16]==16'h6 || cmd_addr_q[31:16]==16'h7) && staged_last[31:16]==cmd_addr_q[31:16]));
    wire cmd_issue_valid=cmd_phase==2 && pending_match && !stopping;
    wire issue_local=cmd_local_q;
    wire [31:0] issue_addr=cmd_addr_q;
    wire [31:0] issue_bytes=cmd_bytes_q;
    wire issue_stream=cmd_stream_q;
    wire [15:0] issue_row=cmd_row_q;
    wire [15:0] issue_k=cmd_k_q;
    wire cmd_accept=cmd_issue_valid && dma_cmd_ready;
    always @(posedge clk or negedge rst_n) begin
      if(!rst_n) begin
        cmd_phase<=0;cmd_addr_q<=0;cmd_bytes_q<=0;cmd_row_q<=0;cmd_k_q<=0;
        cmd_kind_q<=0;cmd_local_q<=0;cmd_stream_q<=0;cmd_fast_q<=0;
        cmd_tile_q<=0;cmd_rows_q<=0;cmd_row_bytes_q<=0;cmd_src_stride_q<=0;
`ifndef SYNTHESIS
        cmd_physical_first_q<=0;cmd_physical_end_q<=0;
`endif
      end else if(state!=RUN || stopping || !cmd_valid) cmd_phase<=0;
      else if(cmd_phase!=0 && !pending_match) cmd_phase<=0;
      else if(cmd_phase==0) begin
        cmd_addr_q<=cmd_addr;cmd_bytes_q<=cmd_bytes;cmd_row_q<=ag_row;cmd_k_q<=ag_k;
        cmd_kind_q<=request_kind;cmd_stream_q<=stream_cmd;
        cmd_fast_q<=fast_local_read && !tile_cmd;
        cmd_tile_q<=tile_cmd;cmd_rows_q<=tile_rows[ROW_COUNT_W-1:0];cmd_row_bytes_q<=sd[ps][K_COUNT_W-1:0];cmd_src_stride_q<=tile_src_stride;
`ifndef SYNTHESIS
        cmd_physical_first_q<=tile_a?ab:bb;cmd_physical_end_q<=tile_a?a_source_end:b_source_end;
`endif
        if(tile_cmd || fast_local_read)begin cmd_local_q<=1;cmd_phase<=2;end
        else cmd_phase<=1;
      end else if(cmd_phase==1) begin
        cmd_local_q<=cmd_bytes_q!=0 && staged_in_sram;cmd_phase<=2;
      end else if(cmd_accept) cmd_phase<=0;
    end
`ifndef SYNTHESIS
    always @(posedge clk)if(ENABLE_OWAIT_OVERLAP && rst_n && state==RUN && cstate==CSTART && pipe_busy && pipe_rsel==c_wsel)
        $fatal(1,"H1: core would overwrite the C set being written back");
    always @(posedge clk)if(ENABLE_OWAIT_OVERLAP && rst_n && rd_valid && dma_busy && owner_bias && ovl && !stopping &&
        (bias_byte_index%P_COLS!=0 || rd_count%4!=0))
        $fatal(1,"H1: wide bias beat not word aligned");
    initial if(ENABLE_V5 && (P_COLS%8!=0)) $fatal(1,"V5 pc_mult needs P_COLS multiple of 8");
    always @(posedge clk)if(ENABLE_OWAIT_OVERLAP && rst_n && state==FINISH && pipe_busy)
        $fatal(1,"H1: task finished with write-back in flight");
    always @(posedge clk)if(rst_n && cmd_accept && cmd_fast_q && !staged_in_sram)
        $fatal(1,"S1 fast local read violates original complete-command range proof");
    always @(posedge clk)if(rst_n && cmd_accept && cmd_tile_q &&
        (!issue_local || !local_envelope(cmd_physical_first_q,cmd_physical_end_q)))
        $fatal(1,"S2 batch read violates complete physical-source envelope proof");
`endif
    reg route_local;
    wire a_cmd_ready,a_busy,a_done,a_rd_valid,a_rd_last,a_wr_ready;
    wire l_cmd_ready,l_busy,l_done,l_rd_valid,l_rd_last,l_wr_ready;
    wire [3:0] a_error,l_error;
    wire [7:0] a_rd_data,l_rd_data;
    wire [P_COLS*8-1:0] l_rd_word;
    wire [31:0] l_rd_count;
    wire [31:0] rd_count=route_local?l_rd_count:32'd1;
    wire [P_COLS*8-1:0] rd_word=route_local?l_rd_word:{{(P_COLS*8-8){1'b0}},a_rd_data};
    wire s_stream_valid=cstate==CSEND && !stopping && out_byte<output_bytes;
    assign dma_cmd_ready=issue_local ? l_cmd_ready : a_cmd_ready;
    assign dma_busy=a_busy || l_busy;
    assign dma_done=a_done || l_done;
    assign dma_error=a_done ? a_error : l_error;
    assign rd_valid=route_local ? l_rd_valid : a_rd_valid;
    assign rd_data=route_local ? l_rd_data : a_rd_data;
    assign rd_last=route_local ? l_rd_last : a_rd_last;
    assign wr_ready=route_local ? l_wr_ready : a_wr_ready;
    v32_local_dma #(.P_BYTES(P_COLS),.ENABLE_TILE_READ(ENABLE_TILE_PIPE),.ENABLE_ISSUE_HOLD(ENABLE_RESID_FUSE),.ENABLE_WIDE_A_L0(ENABLE_WIDE_A && ENABLE_WIDE_A_L0),.MAX_ROWS(MAX_TILE),.MAX_ROW_BYTES(MAX_K),
      .ENABLE_V5(ENABLE_V5)) ldma (
      .clk(clk),.rst_n(rst_n),.cmd_valid(cmd_issue_valid && issue_local),.cmd_ready(l_cmd_ready),
      .cmd_wide(opt_run && !cmd_write && (ENABLE_OWAIT_OVERLAP && bias_request ? ovl : !bias_request &&
        ((ENABLE_WIDE_B && pstate==PB_CMD) ||
         (ENABLE_WIDE_A && pstate==PA_CMD && (!conv_mode || ic>1 ||
           (ENABLE_WIDE_A_L0 && ic==8'd1)))))),
      .cmd_write(cmd_write),.cmd_addr(issue_addr),.cmd_bytes(issue_bytes),.abort(stopping),
      .cmd_im2col(issue_stream),.cmd_row(issue_row),.cmd_k(issue_k),
      .issue_hold(ENABLE_RESID_FUSE && pipe_res_rd),
      .cmd_tile_read(cmd_tile_q),.cmd_rows({{(32-ROW_COUNT_W){1'b0}},cmd_rows_q}),
      .cmd_row_bytes({{(32-K_COUNT_W){1'b0}},cmd_row_bytes_q}),.cmd_src_stride(cmd_src_stride_q),
      .height(ih),.width(iw),.channels(ic),.out_width(ow),.kernel(kernel),.stride(stride),.pad(pad),
      .v5_pstride(v5_pstr),.v5_pad_y(v5_pady),.v5_pad_value(v5_padv),
      .busy(l_busy),.done(l_done),.error(l_error),
      .m_valid(l_rd_valid),.m_ready(!stopping),.m_data(l_rd_data),.m_word(l_rd_word),.m_count(l_rd_count),.m_last(l_rd_last),
      .s_valid(s_stream_valid && route_local),.s_ready(l_wr_ready),
      .s_data(output_byte),.s_last(out_byte==output_bytes-1),
      .lm_rd_en(ldma_rd_en),.lm_rd_addr(ldma_rd_addr),.lm_rd_data(lm_rd_data),.lm_rd_word(lm_rd_word),
      .lm_wr_en(lm_wr_en),.lm_wr_addr(lm_wr_addr),.lm_wr_data(lm_wr_data));
    axi_dma dma (
      .clk(clk),.rst_n(rst_n),.cmd_valid(cmd_issue_valid && !issue_local),.cmd_ready(a_cmd_ready),
      .cmd_write(cmd_write),.cmd_addr(issue_addr),.cmd_bytes(issue_bytes),.abort(stopping),
      .busy(a_busy),.done(a_done),.error(a_error),
      .m_valid(a_rd_valid),.m_ready(!stopping),.m_data(a_rd_data),.m_last(a_rd_last),
      .s_valid(s_stream_valid && !route_local),.s_ready(a_wr_ready),
      .s_data(output_byte),.s_last(out_byte==output_bytes-1),
      .m_axi_araddr(m_axi_araddr),.m_axi_arlen(m_axi_arlen),.m_axi_arsize(m_axi_arsize),
      .m_axi_arburst(m_axi_arburst),.m_axi_arvalid(m_axi_arvalid),.m_axi_arready(m_axi_arready),
      .m_axi_rdata(m_axi_rdata),.m_axi_rresp(m_axi_rresp),.m_axi_rlast(m_axi_rlast),
      .m_axi_rvalid(m_axi_rvalid),.m_axi_rready(m_axi_rready),
      .m_axi_awaddr(m_axi_awaddr),.m_axi_awlen(m_axi_awlen),.m_axi_awsize(m_axi_awsize),
      .m_axi_awburst(m_axi_awburst),.m_axi_awvalid(m_axi_awvalid),.m_axi_awready(m_axi_awready),
      .m_axi_wdata(m_axi_wdata),.m_axi_wstrb(m_axi_wstrb),.m_axi_wlast(m_axi_wlast),
      .m_axi_wvalid(m_axi_wvalid),.m_axi_wready(m_axi_wready),
      .m_axi_bresp(m_axi_bresp),.m_axi_bvalid(m_axi_bvalid),.m_axi_bready(m_axi_bready));
    wire [31:0] core_pe_active;
    wire [31:0] pipe_read_row,pipe_read_col;
    wire [P_COLS*32-1:0] pipe_row_data;
    wire pipe_done;
    wire local_write_fire=lm_out_valid && lm_out_ready;
    function [31:0] count_output_bytes;
        input [P_COLS-1:0] byte_en;
        integer lane;
        begin
            count_output_bytes=0;
            for(lane=0;lane<P_COLS;lane=lane+1)count_output_bytes=count_output_bytes+byte_en[lane];
        end
    endfunction
    wire [31:0] local_write_count=count_output_bytes(lm_out_strb);
    wire [MAX_TILE*32-1:0] pipe_bias;
    wire [MAX_TILE*32-1:0] pipe_mult;
    genvar bidx;
    generate for(bidx=0;bidx<MAX_TILE;bidx=bidx+1)begin: output_bias
        assign pipe_bias[bidx*32+:32]=bias_enable?tile_bias[bidx]:32'd0;
        assign pipe_mult[bidx*32+:32]=tile_mult[bidx];
    end endgenerate
    v32_output_pipe #(.P_COLS(P_COLS),.MAX_ROWS(MAX_TILE),.MAX_COLS(MAX_TILE),.MULT_W(MULT_W),
        .ENABLE_V4(ENABLE_V4),.ENABLE_RESID_FUSE(ENABLE_RESID_FUSE),.ENABLE_V5(ENABLE_V5)) output_pipe(
        .clk(clk),.rst_n(rst_n),.clear(stopping),
        .start(state==RUN && cstate==CPIPESTART && !stopping),
        .rows(sm[cs]),.cols(sn[cs]),.base(output_addr_q),.stride(cstr),
        .biases(pipe_bias),.mults(pipe_mult),.pc_mult(ENABLE_V5 && pcm),.mult(qmult),.shift(qshift),.relu(relu_mode),
        .bias_row(bias_row_mode),.lut_en(out_lut_mode),
        .busy(pipe_busy),.done(pipe_done),
        .c_read_row_index(pipe_read_row),.c_read_col_base(pipe_read_col),.c_row_data(pipe_row_data),
        .out_valid(lm_out_valid),.out_ready(lm_out_ready),.out_addr(lm_out_addr),
        .out_data(lm_out_data),.out_strb(lm_out_strb),.wait_cycles(),
        .res_en(ENABLE_RESID_FUSE && res_on),.res_src(res_src_r),.res_dst(res_dst_r),
        .res_rd_en(pipe_res_rd),.res_rd_addr(pipe_res_addr),.res_rd_word(lm_rd_word),
        .lut_we(lut_we),.lut_addr(lut_addr),.lut_lane_mask(lut_lane_mask),.lut_wdata(lut_wdata));
    v32_gemm_core #(.P(P),.P_ROWS(P_ROWS),.P_COLS(P_COLS),.MAX_M(MAX_TILE),.MAX_N(MAX_TILE),
      .MAX_K(MAX_K),.K_BLOCK(K_BLOCK),.ENABLE_WIDE_B(ENABLE_WIDE_B),.ENABLE_WIDE_A(ENABLE_WIDE_A),.ENABLE_TILE_PIPE(ENABLE_TILE_PIPE),
      .ENABLE_C_PINGPONG(ENABLE_OWAIT_OVERLAP)) core (
      .clk(clk),.rst_n(rst_n),.soft_clear(stopping),.start(state==RUN && cstate==CSTART && !stopping),
      .tile_pipe_enable(tile_pipe_run),
      .matrix_m(sm[cs]),.matrix_n(sn[cs]),.matrix_k(sd[cs]),.timeout_cycles(32'd0),
      .compute_a_buffer(sa[cs]),.compute_b_buffer(sb[cs]),.accumulate(sk[cs]!=0),
      .busy(core_busy),.done(core_done),.error_code(core_error),
      .perf_cycles(),.feed_cycles(),.drain_cycles(),.store_cycles(),
      .perf_pe_active(core_pe_active),
      .host_we(host_we),.host_sel(host_sel),.host_buffer(host_buffer),.host_index(host_index),
      .c_read_index(out_row*MAX_TILE+out_col),
      .c_read_row_index(pipe_read_row),.c_read_col_base(pipe_read_col),.c_row_data(pipe_row_data),
      .host_word_data(padding_write?{P_COLS*8{1'b0}}:rd_word),.host_bytes(padding_write?32'd1:rd_count),
      .host_wdata(padding_write?8'd0:rd_data),.host_rdata(host_rdata),
      .c_wsel(c_wsel),.c_rsel(ovl?pipe_rsel:c_wsel));

    integer i;
    always @(posedge clk or negedge rst_n) begin
      if(!rst_n) begin
        state<=IDLE;pstate<=PI;cstate<=CI;busy<=0;done<=0;error_code<=0;
        m<=0;n<=0;k<=0;ab<=0;bb<=0;cb<=0;astr<=0;bstr<=0;cstr<=0;tm<=0;tn<=0;deadline<=0;
        pr<=0;pc<=0;pk<=0;load_row<=0;load_index<=0;out_row<=0;out_col<=0;out_byte<=0;
        output_addr_q<=0;
        ps<=0;cs<=0;producer_done<=0;b_hit<=0;owner_write<=0;owner_bias<=0;
        conv_mode<=0;quant_mode<=0;bias_enable<=0;relu_mode<=0;ih<=0;iw<=0;ic<=0;ow<=0;
        bias_row_mode<=0;out_lut_mode<=0;
        c_wsel<=0;pipe_rsel<=0;bpf<=0;res_src_r<=0;res_dst_r<=0;res_on<=0;
        // H1: word-wide bias makes tile_bias plain enabled registers; give them a
        // reset (values are always loaded before use) so no hold-feedback mux is inferred.
        if(ENABLE_OWAIT_OVERLAP)for(i=0;i<MAX_TILE;i=i+1)tile_bias[i]<=0;
        if(ENABLE_V5)for(i=0;i<MAX_TILE;i=i+1)tile_mult[i]<=0;
        pcm<=0;v5_pstr<=0;v5_pady<=0;v5_padv<=0;
        opt_run<=0;bias_cached<=0;bias_col_tag<=0;bias_count_tag<=0;
        a_range_local<=0;b_range_local<=0;bias_range_local<=0;a_tile_range_local<=0;
        load_batch<=0;
`ifndef SYNTHESIS
        a_source_end<=0;b_source_end<=0;
`endif
        kernel<=0;stride<=0;pad<=0;bias_base<=0;qmult<=0;qshift<=0;
        segment_address<=0;segment_count<=0;segment_end<=0;bias_byte_index<=0;
        perf_total<=0;perf_load<=0;perf_compute<=0;perf_store<=0;perf_overlap<=0;perf_wait<=0;
        perf_read_bytes<=0;perf_write_bytes<=0;perf_reuse_a_bytes<=0;perf_reuse_b_bytes<=0;
        perf_tiles<=0;perf_k_tiles<=0;
        perf_pe_active<=0;perf_a_wait<=0;perf_b_wait<=0;perf_out_wait<=0;
        route_local<=0;
        perf_local_words<=0;perf_ddr_cmds<=0;perf_local_cmds<=0;perf_ddr_bytes<=0;perf_local_bytes<=0;
        for(i=0;i<2;i=i+1) begin
          slot_state[i]<=FREE;sr[i]<=0;sc[i]<=0;sk[i]<=0;sm[i]<=0;sn[i]<=0;sd[i]<=0;sa[i]<=0;sb[i]<=0;
          av[i]<=0;bv[i]<=0;ar_tag[i]<=0;ak_tag[i]<=0;am_tag[i]<=0;ad_tag[i]<=0;
          bc_tag[i]<=0;bk_tag[i]<=0;bn_tag[i]<=0;bd_tag[i]<=0;
        end
      end else begin
        done<=0;
        if(busy) perf_total<=perf_total+1;
        if(state==RUN) begin
          if(pstate!=PI || read_active)perf_load<=perf_load+1;
          if(cstate==CSTART || cstate==CWAIT)perf_compute<=perf_compute+1;
          if(cstate>=CADDR)perf_store<=perf_store+1;
          if(cstate>=CADDR)perf_out_wait<=perf_out_wait+1;
          if(cstate==CI && slot_state[cs]!=READY)begin
            if(pstate==PA_CMD || pstate==PA_WAIT || pstate==PA_AG_START || pstate==PA_AG_WAIT || pstate==PA_ZERO)
                perf_a_wait<=perf_a_wait+1;
            if(pstate==PB_CMD || pstate==PB_WAIT)perf_b_wait<=perf_b_wait+1;
          end
          if(cstate==CWAIT && core_done)perf_pe_active<=perf_pe_active+core_pe_active;
          if(read_active && core_busy)perf_overlap<=perf_overlap+1;
          if(cstate==CI && slot_state[cs]!=READY)perf_wait<=perf_wait+1;
          if(host_we && !padding_write)perf_read_bytes<=perf_read_bytes+rd_count;
          if(cstate==CSEND && wr_ready && !stopping && out_byte<output_bytes)
            perf_write_bytes<=perf_write_bytes+1;
          if(local_write_fire)perf_write_bytes<=perf_write_bytes+local_write_count;
          perf_local_words<=perf_local_words+{31'd0,local_write_fire}+{31'd0,(l_rd_valid && !stopping)}+{31'd0,(route_local && s_stream_valid && l_wr_ready)};
          if(local_write_fire || (cmd_accept && issue_local))begin
            perf_local_cmds<=perf_local_cmds+{31'd0,local_write_fire}+{31'd0,(cmd_accept && issue_local)};
            perf_local_bytes<=perf_local_bytes+(local_write_fire?local_write_count:32'd0)+
                ((cmd_accept && issue_local)?issue_bytes:32'd0);
          end
          if(cmd_accept)begin
            owner_write<=cmd_write;owner_bias<=bias_request;route_local<=issue_local;
            if(!cmd_write && !bias_request)load_batch<=cmd_tile_q;
            if(!issue_local)begin perf_ddr_cmds<=perf_ddr_cmds+1;perf_ddr_bytes<=perf_ddr_bytes+issue_bytes;end
          end
          if(rd_valid && dma_busy && owner_bias && !stopping)begin
            if(ENABLE_OWAIT_OVERLAP && ovl)begin
              // Word-wide bias: every beat but the last carries P_COLS bytes, so
              // a beat always starts at a P_COLS-byte boundary and fills the
              // P_COLS/4 entries of beat number bias_byte_index/P_COLS. Constant
              // entry indices: no variable-index RAM write.
              if(ENABLE_V5 && pcm)begin
                // V5: a beat holds P_COLS/8 {bias,mult} pairs
                for(i=0;i<MAX_TILE;i=i+1)
                  if(i/(P_COLS/8)==bias_byte_index/P_COLS && (i%(P_COLS/8))*8<rd_count)begin
                    tile_bias[i]<=rd_word[(i%(P_COLS/8))*64+:32];
                    tile_mult[i]<=rd_word[(i%(P_COLS/8))*64+32+:32];
                  end
              end else
              for(i=0;i<MAX_TILE;i=i+1)
                if(i/(P_COLS/4)==bias_byte_index/P_COLS && (i%(P_COLS/4))*4<rd_count)
                  tile_bias[i]<=rd_word[(i%(P_COLS/4))*32+:32];
              bias_byte_index<=bias_byte_index+rd_count;
            end else begin
            if(ENABLE_V5 && pcm)begin
              if(bias_byte_index[2])tile_mult[bias_byte_index[TIW+2:3]][(bias_byte_index[1:0])*8+:8]<=rd_data;
              else tile_bias[bias_byte_index[TIW+2:3]][(bias_byte_index[1:0])*8+:8]<=rd_data;
            end else
            tile_bias[bias_byte_index[TIW+1:2]][(bias_byte_index[1:0])*8+:8]<=rd_data;
            bias_byte_index<=bias_byte_index+1;
            end
          end
        end
        if(state==RUN && (cancel || timeout_now || detected_error || core_failed))begin
          error_code<=cancel ? 8'h41 : timeout_now ? 8'h40 : detected_error ? {4'h2,dma_error} : {4'h3,core_error};
          state<=DRAIN;
        end else case(state)
          IDLE: if(start) begin
            busy<=1;error_code<=0;state<=invalid ? FINISH : RUN;
            if(invalid)error_code<=1;
            m<=cfg_m;n<=cfg_n;k<=cfg_k;ab<=cfg_a_base;bb<=cfg_bt_base;cb<=cfg_c_base;
            conv_mode<=cfg_im2col;quant_mode<=cfg_out_int8;bias_enable<=cfg_bias_enable;relu_mode<=cfg_relu;
            bias_row_mode<=ENABLE_V4 && cfg_bias_row;out_lut_mode<=ENABLE_V4 && cfg_out_lut;
            opt_run<=opt_enable;bias_cached<=0;pcm<=ENABLE_V5 && cfg_pc_mult;
            v5_pstr<=cfg_pstride;v5_pady<=cfg_pad_y;v5_padv<=cfg_pad_value;
            a_range_local<=local_envelope(cfg_a_base,a_end) &&
                (!cfg_im2col || local_envelope(cfg_a_base,a_command_end));
            b_range_local<=local_envelope(cfg_bt_base,b_end);
            a_tile_range_local<=local_envelope(cfg_a_base,a_end);
            load_batch<=0;
`ifndef SYNTHESIS
`ifdef V5_LEAN
            a_source_end<=a_end_full;b_source_end<=b_end_full;
`else
            a_source_end<=a_end;b_source_end<=b_end;
`endif
`endif
            bias_range_local<=local_envelope(cfg_bias_base,bias_end);
            ih<=cfg_height;iw<=cfg_width;ic<=cfg_channels;ow<=cfg_out_width;
            kernel<=cfg_kernel;stride<=cfg_stride;pad<=cfg_pad;bias_base<=cfg_bias_base;qmult<=cfg_mult;qshift<=cfg_shift;
            astr<=cfg_a_stride;bstr<=cfg_bt_stride;cstr<=cfg_c_stride;tm<=cfg_tile_m;tn<=cfg_tile_n;deadline<=cfg_timeout_cycles;
            pstate<=PI;cstate<=CI;pr<=0;pc<=0;pk<=0;ps<=0;cs<=0;producer_done<=0;
            load_row<=0;load_index<=0;out_row<=0;out_col<=0;out_byte<=0;
            perf_total<=0;perf_load<=0;perf_compute<=0;perf_store<=0;perf_overlap<=0;perf_wait<=0;
            perf_read_bytes<=0;perf_write_bytes<=0;perf_reuse_a_bytes<=0;perf_reuse_b_bytes<=0;
            perf_tiles<=0;perf_k_tiles<=0;
            perf_pe_active<=0;perf_a_wait<=0;perf_b_wait<=0;perf_out_wait<=0;
            perf_local_words<=0;perf_ddr_cmds<=0;perf_local_cmds<=0;perf_ddr_bytes<=0;perf_local_bytes<=0;
            for(i=0;i<2;i=i+1)begin slot_state[i]<=FREE;av[i]<=0;bv[i]<=0;end
            c_wsel<=0;pipe_rsel<=0;bpf<=0;
            // offsets from the C tensor base (two's complement, 32-bit wrap)
            res_src_r<=ENABLE_RESID_FUSE ? cfg_res_src-cfg_c_base : 32'd0;res_dst_r<=ENABLE_RESID_FUSE ? cfg_res_dst-cfg_c_base : 32'd0;
            res_on<=ENABLE_RESID_FUSE && cfg_res_dst!=0;
          end
          RUN: begin
            if(ENABLE_OWAIT_OVERLAP)begin
              // Bias prefetch for the tile now starting its last K slice. The
              // previous tile's output pipe already latched its biases.
              if(bpf==2'd0 && cstate==CSTART && ovl && bias_enable && sk[cs]+sd[cs]>=k && !bias_hit)bpf<=2'd1;
              if(bpf==2'd1 && cmd_accept && bias_request)begin bias_byte_index<=0;bpf<=2'd2;end
              if(bpf==2'd2 && dma_done && owner_bias)begin
                if(bias_byte_index!=((bias_row_mode?sm[cs]:sn[cs])<<bias_sh))begin error_code<=8'h32;state<=DRAIN;end
                else begin
                  bias_cached<=1;bpf<=2'd0;
                  bias_col_tag<=bias_row_mode?sr[cs]:sc[cs];bias_count_tag<=bias_row_mode?sm[cs]:sn[cs];
                end
              end
            end
            case(pstate)
              PI: if(!producer_done && slot_state[ps]==FREE &&
                  (ENABLE_OVERLAP || (cstate==CI && slot_state[!ps]==FREE)) &&
                  (ah || a0_free || a1_free) && (bh || b0_free || b1_free))begin
                slot_state[ps]<=LOADING;sr[ps]<=pr;sc[ps]<=pc;sk[ps]<=pk;sm[ps]<=pm;sn[ps]<=pn;sd[ps]<=pd;
                sa[ps]<=choose_a;sb[ps]<=choose_b;b_hit<=bh;load_row<=0;load_index<=0;
                if(ah)perf_reuse_a_bytes<=perf_reuse_a_bytes+pm*pd;else av[choose_a]<=0;
                if(bh)perf_reuse_b_bytes<=perf_reuse_b_bytes+pn*pd;else bv[choose_b]<=0;
                pstate<=ah ? (bh ? PCOMMIT : PB_CMD) : (conv_mode && !stream_a ? PA_AG_START : PA_CMD);
              end
              PA_AG_START:pstate<=PA_AG_WAIT;
              PA_AG_WAIT:if(ag_done)begin
                segment_address<=ag_address;segment_count<={16'd0,ag_count};
                segment_end<=load_index+{16'd0,ag_count};pstate<=ag_zero?PA_ZERO:PA_CMD;
              end
              PA_ZERO:begin
                load_index<=load_index+1;
                if(load_index+1==segment_end)begin
                  if(load_index+1<sd[ps])pstate<=PA_AG_START;
                  else if(load_row+1<sm[ps])begin load_row<=load_row+1;load_index<=0;pstate<=PA_AG_START;end
                  else begin
                    av[sa[ps]]<=1;ar_tag[sa[ps]]<=sr[ps];ak_tag[sa[ps]]<=sk[ps];am_tag[sa[ps]]<=sm[ps];ad_tag[sa[ps]]<=sd[ps];
                    load_row<=0;load_index<=0;pstate<=b_hit?PCOMMIT:PB_CMD;
                  end
                end
              end
              PA_CMD: if(cmd_accept && !cmd_write && !bias_request)begin
                if(!conv_mode || stream_a)load_index<=0;pstate<=PA_WAIT;
              end
              PA_WAIT:begin
                if(host_we)begin
                  if(load_batch && load_index+rd_count==sd[ps])begin load_index<=0;load_row<=load_row+1;end
                  else load_index<=load_index+rd_count;
                end
                if(dma_done && !owner_write && !owner_bias)begin
                  if(load_batch ? (load_row!=sm[ps] || load_index!=0) :
                     load_index!=(conv_mode && !stream_a ? segment_end : sd[ps]))begin error_code<=8'h31;state<=DRAIN;end
                  else if(!load_batch && conv_mode && !stream_a && load_index<sd[ps])pstate<=PA_AG_START;
                  else if(!load_batch && load_row+1<sm[ps])begin load_row<=load_row+1;load_index<=0;pstate<=conv_mode && !stream_a ? PA_AG_START : PA_CMD;end
                  else begin
                    av[sa[ps]]<=1;ar_tag[sa[ps]]<=sr[ps];ak_tag[sa[ps]]<=sk[ps];am_tag[sa[ps]]<=sm[ps];ad_tag[sa[ps]]<=sd[ps];
                    load_row<=0;load_index<=0;pstate<=b_hit ? PCOMMIT : PB_CMD;
                  end
                end
              end
              PB_CMD:if(cmd_accept && !cmd_write && !bias_request)begin load_index<=0;pstate<=PB_WAIT;end
              PB_WAIT:begin
                if(host_we)begin
                  if(load_batch && load_index+rd_count==sd[ps])begin load_index<=0;load_row<=load_row+1;end
                  else load_index<=load_index+rd_count;
                end
                if(dma_done && !owner_write && !owner_bias)begin
                  if(load_batch ? (load_row!=sn[ps] || load_index!=0) : load_index!=sd[ps])begin error_code<=8'h31;state<=DRAIN;end
                  else if(!load_batch && load_row+1<sn[ps])begin load_row<=load_row+1;pstate<=PB_CMD;end
                  else begin
                    bv[sb[ps]]<=1;bc_tag[sb[ps]]<=sc[ps];bk_tag[sb[ps]]<=sk[ps];bn_tag[sb[ps]]<=sn[ps];bd_tag[sb[ps]]<=sd[ps];
                    pstate<=PCOMMIT;
                  end
                end
              end
              PCOMMIT:begin
                slot_state[ps]<=READY;pstate<=PI;ps<=!ps;
                if(pk+pd<k)pk<=pk+pd;
                else begin
                  pk<=0;
                  if(pc+pn<n)pc<=pc+pn;
                  else begin pc<=0;if(pr+pm<m)pr<=pr+pm;else producer_done<=1;end
                end
              end
              default:begin error_code<=8'h7f;state<=DRAIN;end
            endcase
            case(cstate)
              CI:if(slot_state[cs]==READY)cstate<=CSTART;
              CSTART:begin slot_state[cs]<=COMPUTING;cstate<=CWAIT;end
              CWAIT:if(core_done)begin
                perf_k_tiles<=perf_k_tiles+1;
                if(sk[cs]+sd[cs]<k)begin slot_state[cs]<=FREE;cs<=!cs;cstate<=CI;end
                else begin
                  out_row<=0;out_col<=0;if(bpf==2'd0)bias_byte_index<=0;
                  cstate<=bias_enable && !bias_hit?(ENABLE_OWAIT_OVERLAP && bpf!=2'd0 ? CBPF : CBIAS_CMD):CADDR;
                end
              end
              CADDR:begin output_addr_q<=output_addr;cstate<=local_output?CPIPESTART:CDELAY;end
              CDELAY:cstate<=CCAPTURE;
              CBIAS_CMD:if(cmd_accept && bias_request)begin bias_byte_index<=0;cstate<=CBIAS_WAIT;end
              CBIAS_WAIT:if(dma_done && owner_bias)begin
                if(bias_byte_index!=((bias_row_mode?sm[cs]:sn[cs])<<bias_sh))begin error_code<=8'h32;state<=DRAIN;end
                else begin
                  bias_cached<=1;cstate<=CADDR;
                  bias_col_tag<=bias_row_mode?sr[cs]:sc[cs];bias_count_tag<=bias_row_mode?sm[cs]:sn[cs];
                end
              end
              CCAPTURE:cstate<=CQWAIT;
              CQWAIT:if(qvalid)begin
                output_words[out_col[TIW-1:0]]<=quant_mode?{24'd0,qdata}:qraw;
                if(out_col+1<sn[cs])begin out_col<=out_col+1;cstate<=CADDR;end
                else begin out_byte<=0;cstate<=CCMD;end
              end
              CCMD:if(cmd_accept && cmd_write)cstate<=CSEND;
              CSEND:begin
                if(wr_ready && out_byte<output_bytes)out_byte<=out_byte+1;
                if(dma_done && owner_write)begin
                  if(out_row+1<sm[cs])begin out_row<=out_row+1;out_col<=0;cstate<=CADDR;end
                  else begin
                    perf_tiles<=perf_tiles+1;slot_state[cs]<=FREE;cs<=!cs;cstate<=CI;
                    if(sr[cs]+sm[cs]==m && sc[cs]+sn[cs]==n)state<=FINISH;
                  end
                end
              end
              CPIPESTART:if(ENABLE_OWAIT_OVERLAP && ovl)begin
                // Start write-back as soon as the pipe is idle, then release
                // the slot and switch the core to the other C set.
                if(!pipe_busy)begin
                  pipe_rsel<=c_wsel;c_wsel<=!c_wsel;
                  perf_tiles<=perf_tiles+1;slot_state[cs]<=FREE;cs<=!cs;
                  cstate<=(sr[cs]+sm[cs]==m && sc[cs]+sn[cs]==n)?CDRAIN:CI;
                end
              end else cstate<=CPIPEWAIT;
              CBPF:if(bpf==2'd0)cstate<=bias_hit?CADDR:CBIAS_CMD;
              // Task boundary: the next task may read this output; drain first.
              CDRAIN:if(!pipe_busy)state<=FINISH;
              CPIPEWAIT:if(pipe_done)begin
                perf_tiles<=perf_tiles+1;slot_state[cs]<=FREE;cs<=!cs;cstate<=CI;
                if(sr[cs]+sm[cs]==m && sc[cs]+sn[cs]==n)state<=FINISH;
              end
              default:begin error_code<=8'h7f;state<=DRAIN;end
            endcase
          end
          DRAIN:if(!dma_busy)state<=FINISH;
          FINISH:begin busy<=0;done<=1;state<=IDLE;end
          default:begin error_code<=8'h7f;state<=DRAIN;end
        endcase
      end
    end
endmodule
