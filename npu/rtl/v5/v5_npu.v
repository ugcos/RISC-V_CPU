`timescale 1ns/1ps
// V5 NPU: layer engine + V4.1 GEMM scheduler/core (ENABLE_V5) + v5_local_mem.
// The scheduler only ever sees local addresses; its DDR AXI port is tied off
// (any DDR-routed command would be a descriptor error, asserted in sim).
module v5_npu #(parameter P=8, parameter LEN_W=24, parameter MAX_K=512, parameter MAX_DIM=2048) (
    input wire clk, input wire rst_n,
    input wire start, input wire [31:0] desc_base, input wire [15:0] first_layer, input wire [15:0] stop_after,
    output wire busy, output wire done, output wire [7:0] error, output wire [15:0] cur_layer,
    output wire [31:0] run_cycles,
    input wire [12:0] perf_raddr, output wire [31:0] perf_rdata,
    output wire own,
    output wire rd_cmd_valid, input wire rd_cmd_ready, output wire [31:0] rd_cmd_addr, output wire [LEN_W-1:0] rd_cmd_lines,
    input wire rd_valid, input wire [255:0] rd_data, output wire rd_ready, input wire rd_idle,
    output wire wr_cmd_valid, input wire wr_cmd_ready, output wire [31:0] wr_cmd_addr, output wire [LEN_W-1:0] wr_cmd_lines,
    output wire wr_valid, input wire wr_ready, output wire [255:0] wr_data, output wire [31:0] wr_strb,
    input wire wr_idle, input wire dma_err
);
    wire lw_en, lr_en; wire [31:0] lw_addr, lw_strb, lr_addr; wire [255:0] lw_data, lr_data;
    wire s_start, s_busy, s_done; wire [7:0] s_error;
    wire [31:0] s_m, s_n, s_k, s_a, s_bt, s_c, s_astr, s_bstr, s_cstr, s_bias; wire [4:0] s_shift; wire s_lut;
    wire lut_we; wire [8:0] lut_addr; wire [P-1:0] lut_mask; wire [7:0] lut_wdata;
    wire s_im2col, s_s2; wire [7:0] s_h, s_w, s_ch, s_ow, s_padv; wire [15:0] s_pstride;
    wire v_start, v_busy, v_done; wire [1:0] v_op; wire [31:0] v_src0, v_src1, v_dst; wire [15:0] v_h, v_w, v_c; wire [7:0] v_pad;
    v5_layer_engine #(.P_COLS(P),.LEN_W(LEN_W)) engine(.clk(clk),.rst_n(rst_n),
        .start(start),.desc_base(desc_base),.first_layer(first_layer),.stop_after(stop_after),
        .busy(busy),.done(done),.error(error),.cur_layer(cur_layer),.run_cycles(run_cycles),
        .perf_raddr(perf_raddr),.perf_rdata(perf_rdata),.own(own),
        .rd_cmd_valid(rd_cmd_valid),.rd_cmd_ready(rd_cmd_ready),.rd_cmd_addr(rd_cmd_addr),.rd_cmd_lines(rd_cmd_lines),
        .rd_valid(rd_valid),.rd_data(rd_data),.rd_ready(rd_ready),.rd_idle(rd_idle),
        .wr_cmd_valid(wr_cmd_valid),.wr_cmd_ready(wr_cmd_ready),.wr_cmd_addr(wr_cmd_addr),.wr_cmd_lines(wr_cmd_lines),
        .wr_valid(wr_valid),.wr_ready(wr_ready),.wr_data(wr_data),.wr_strb(wr_strb),.wr_idle(wr_idle),.dma_err(dma_err),
        .lw_en(lw_en),.lw_addr(lw_addr),.lw_data(lw_data),.lw_strb(lw_strb),
        .lr_en(lr_en),.lr_addr(lr_addr),.lr_data(lr_data),
        .s_start(s_start),.s_busy(s_busy),.s_done(s_done),.s_error(s_error),
        .s_m(s_m),.s_n(s_n),.s_k(s_k),.s_a(s_a),.s_bt(s_bt),.s_c(s_c),.s_astr(s_astr),.s_bstr(s_bstr),.s_cstr(s_cstr),
        .s_bias(s_bias),.s_shift(s_shift),.s_lut(s_lut),
        .lut_we(lut_we),.lut_addr(lut_addr),.lut_mask(lut_mask),.lut_wdata(lut_wdata),
        .s_im2col(s_im2col),.s_h(s_h),.s_w(s_w),.s_ch(s_ch),.s_ow(s_ow),.s_s2(s_s2),.s_pstride(s_pstride),.s_padv(s_padv),
        .v_start(v_start),.v_op(v_op),.v_src0(v_src0),.v_src1(v_src1),.v_dst(v_dst),.v_h(v_h),.v_w(v_w),.v_c(v_c),.v_pad(v_pad),
        .v_busy(v_busy),.v_done(v_done));

    wire lm_rd_en, lm_wr_en, lm_out_valid, lm_out_ready;
    wire [31:0] lm_rd_addr, lm_wr_addr, lm_out_addr; wire [7:0] lm_rd_data, lm_wr_data;
    wire [P*8-1:0] lm_rd_word, lm_out_data; wire [P-1:0] lm_out_strb;
    // vector unit; shares the local read port and out port with the scheduler (never concurrent)
    wire vr_en, vo_valid; wire [31:0] vr_addr, vo_addr; wire [P*8-1:0] vo_data;
    v5_vec #(.P(P)) vec(.clk(clk),.rst_n(rst_n),.start(v_start),.op(v_op),.src0(v_src0),.src1(v_src1),.dst(v_dst),
        .h(v_h),.w(v_w),.c(v_c),.pad(v_pad),.busy(v_busy),.done(v_done),
        .rd_en(vr_en),.rd_addr(vr_addr),.rd_word(lm_rd_word),
        .out_valid(vo_valid),.out_addr(vo_addr),.out_data(vo_data));
    wire s_arvalid, s_awvalid, s_wvalid;
    wire sc_rd_en, sc_out_valid; wire [31:0] sc_rd_addr, sc_out_addr; wire [P*8-1:0] sc_out_data; wire [P-1:0] sc_out_strb;
    assign lm_rd_en=v_busy?vr_en:sc_rd_en;          assign lm_rd_addr=v_busy?vr_addr:sc_rd_addr;
    assign lm_out_valid=v_busy?vo_valid:sc_out_valid; assign lm_out_addr=v_busy?vo_addr:sc_out_addr;
    assign lm_out_data=v_busy?vo_data:sc_out_data;    assign lm_out_strb=v_busy?{P{1'b1}}:sc_out_strb;
    npu_v32_scheduler #(.P(P),.P_ROWS(P),.P_COLS(P),.MULT_W(20),.MAX_TILE(16),.MAX_K(MAX_K),.LEGACY_MAX_K(64),
        .K_BLOCK(16),.MAX_DIM(MAX_DIM),.ENABLE_WIDE_B(1),.ENABLE_WIDE_A(1),.ENABLE_WIDE_A_L0(1),.ENABLE_OUT_PIPE(1),
        .ENABLE_TILE_PIPE(1),.ENABLE_WIDE_FEED(0),.ENABLE_STREAM_IM2COL(1),.ENABLE_V4(1),
        .ENABLE_OWAIT_OVERLAP(1),.ENABLE_RESID_FUSE(0),.ENABLE_V5(1)) sched(
        .clk(clk),.rst_n(rst_n),.start(s_start),.cancel(1'b0),.opt_enable(1'b1),
`ifdef V5_LEAN
        // V5_LEAN: local bases < 0x8_0000 (19 bits), M/N/K <= MAX_DIM (12 bits), strides < 64 KiB
        .cfg_m({20'd0,s_m[11:0]}),.cfg_n({20'd0,s_n[11:0]}),.cfg_k({20'd0,s_k[11:0]}),
        .cfg_a_base({13'd0,s_a[18:0]}),.cfg_bt_base({13'd0,s_bt[18:0]}),.cfg_c_base({13'd0,s_c[18:0]}),
        .cfg_a_stride({16'd0,s_astr[15:0]}),.cfg_bt_stride({16'd0,s_bstr[15:0]}),.cfg_c_stride({16'd0,s_cstr[15:0]}),
`else
        .cfg_m(s_m),.cfg_n(s_n),.cfg_k(s_k),.cfg_a_base(s_a),.cfg_bt_base(s_bt),.cfg_c_base(s_c),
        .cfg_a_stride(s_astr),.cfg_bt_stride(s_bstr),.cfg_c_stride(s_cstr),
`endif
        .cfg_tile_m(32'd16),.cfg_tile_n(32'd16),.cfg_timeout_cycles(32'd0),
        .cfg_im2col(s_im2col),.cfg_out_int8(1'b1),.cfg_bias_enable(1'b1),.cfg_relu(1'b0),
        .cfg_height(s_h),.cfg_width(s_w),.cfg_channels(s_ch),.cfg_out_width(s_ow),
        // kernel/pad are constants (3x3, pad 1): they are read only for im2col tasks, and a
        // register-driven kernel turned kernel*kernel*channels into an APM with too many CEs (DRC-0031)
        .cfg_kernel(2'd3),.cfg_stride(s_s2?2'd2:2'd1),.cfg_pad(2'd1),
        .cfg_pstride(s_pstride),.cfg_pad_y(2'd0),.cfg_pad_value(s_padv),
`ifdef V5_LEAN
        .cfg_bias_base({13'd0,s_bias[18:0]}),.cfg_mult(32'd0),.cfg_shift(s_shift),
`else
        .cfg_bias_base(s_bias),.cfg_mult(32'd0),.cfg_shift(s_shift),
`endif
        .cfg_res_src(32'd0),.cfg_res_dst(32'd0),.cfg_bias_row(1'b0),.cfg_out_lut(s_lut),
        .cfg_pc_mult(1'b1),.lut_we(lut_we),.lut_addr(lut_addr),.lut_lane_mask(lut_mask),.lut_wdata(lut_wdata),
        .lm_rd_en(sc_rd_en),.lm_rd_addr(sc_rd_addr),.lm_rd_data(lm_rd_data),.lm_rd_word(lm_rd_word),
        .lm_wr_en(lm_wr_en),.lm_wr_addr(lm_wr_addr),.lm_wr_data(lm_wr_data),
        .lm_out_valid(sc_out_valid),.lm_out_ready(lm_out_ready),.lm_out_addr(sc_out_addr),
        .lm_out_data(sc_out_data),.lm_out_strb(sc_out_strb),
        .perf_pe_active(),.perf_a_wait(),.perf_b_wait(),.perf_out_wait(),.perf_local_words(),
        .perf_ddr_cmds(),.perf_local_cmds(),.perf_ddr_bytes(),.perf_local_bytes(),
        .busy(s_busy),.done(s_done),.error_code(s_error),
        .perf_total(),.perf_load(),.perf_compute(),.perf_store(),.perf_overlap(),.perf_wait(),
        .perf_read_bytes(),.perf_write_bytes(),.perf_reuse_a_bytes(),.perf_reuse_b_bytes(),.perf_tiles(),.perf_k_tiles(),
        .m_axi_araddr(),.m_axi_arlen(),.m_axi_arsize(),.m_axi_arburst(),.m_axi_arvalid(s_arvalid),.m_axi_arready(1'b0),
        .m_axi_rdata(32'd0),.m_axi_rresp(2'd0),.m_axi_rlast(1'b0),.m_axi_rvalid(1'b0),.m_axi_rready(),
        .m_axi_awaddr(),.m_axi_awlen(),.m_axi_awsize(),.m_axi_awburst(),.m_axi_awvalid(s_awvalid),.m_axi_awready(1'b0),
        .m_axi_wdata(),.m_axi_wstrb(),.m_axi_wlast(),.m_axi_wvalid(s_wvalid),.m_axi_wready(1'b0),
        .m_axi_bresp(2'd0),.m_axi_bvalid(1'b0),.m_axi_bready());
    v5_local_mem #(.P_COLS(P),.REGION3_BYTES(4096)) lmem(.clk(clk),
        .rd_en(lm_rd_en),.rd_addr(lm_rd_addr),.rd_data(lm_rd_data),.rd_word_data(lm_rd_word),
        .out_valid(lm_out_valid),.out_ready(lm_out_ready),.out_addr(lm_out_addr),.out_data(lm_out_data),.out_strb(lm_out_strb),
        .lw_en(lw_en),.lw_addr(lw_addr),.lw_data(lw_data),.lw_strb(lw_strb),
        .lr_en(lr_en),.lr_addr(lr_addr),.lr_data(lr_data));
`ifndef SYNTHESIS
    always @(posedge clk) if(rst_n && v_busy && (s_busy || sc_rd_en || sc_out_valid))
        $fatal(1,"v5_npu: vector unit and scheduler active together");
    always @(posedge clk) if(rst_n && (s_arvalid||s_awvalid||lm_wr_en))
        $fatal(1,"v5_npu: scheduler issued a DDR or byte-write command (descriptor error)");
`ifdef V5_LEAN
    always @(posedge clk) if(rst_n && s_start && (s_m[31:12]!=0 || s_n[31:12]!=0 || s_k[31:12]!=0 ||
        s_a[31:19]!=0 || s_bt[31:19]!=0 || s_c[31:19]!=0 || s_bias[31:19]!=0 ||
        s_astr[31:16]!=0 || s_bstr[31:16]!=0 || s_cstr[31:16]!=0))
        $fatal(1,"v5_npu: V5_LEAN scheduler field out of the narrowed range");
`endif
`endif
endmodule
