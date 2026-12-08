// AXI-B1 unit test (D4 G2-a, G2-b, G4-a): native CPU backend driver -> soc_cpu_axi_master ->
// soc_axi_fabric -> {soc_axil_native x2 -> native memory models, soc_ctrl, soc_ddr_bridge} and
// soc_ddr_arbiter <- burst master (v5_wdma-like, RREADY=1) -> ddr_v5_model (HMIC stand-in).
// Independent byte scoreboards for every target; random backpressure everywhere; plusargs seed=, ops=.
`timescale 1ns/1ps
module tb_soc_axi_unit;
    parameter bit LineBuf = 0;                          // soc_ddr_bridge one-line read buffer (tb_soc_axi_unit_linebuf)
    parameter bit Burst = 0;                            // BurstRead in master, fabric and bridge (tb_soc_axi_unit_burst*)
    localparam logic [31:0] DdrBytes = 32'h02000000;   // ddr_v5_model: 32 MiB
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    integer seed = 1, ops = 3000, errors = 0;
    integer lb_hits = 0;
  // reads answered from the bridge line buffer (must be exercised when LineBuf = 1)
    // ---------------- DDR model (HMIC stand-in) ----------------
    logic ref_clk = 0; always #4 ref_clk = ~ref_clk;
    logic por_n = 0;
    wire core_clk, pll_lock, cpd_lock, init_done;
    wire [31:0] h_araddr, h_awaddr; wire [7:0] h_arlen, h_awlen, h_arid, h_awid, h_rid, h_bid;
    wire [2:0] h_arsize, h_awsize; wire [1:0] h_arburst, h_awburst, h_rresp, h_bresp;
    wire h_arvalid, h_arready, h_rlast, h_rvalid, h_rready, h_awvalid, h_awready, h_wlast, h_wvalid, h_wready, h_bvalid, h_bready;
    wire [255:0] h_rdata, h_wdata; wire [31:0] h_wstrb;
    ddr3_100pro_v115 ddr(.ref_clk(ref_clk), .resetn(por_n), .core_clk(core_clk), .pll_lock(pll_lock),
        .phy_pll_lock(), .gpll_lock(), .rst_gpll_lock(), .ddrphy_cpd_lock(cpd_lock), .ddr_init_done(init_done),
        .axi_araddr(h_araddr[29:0]), .axi_arlen(h_arlen), .axi_arsize(h_arsize), .axi_arburst(h_arburst),
        .axi_arvalid(h_arvalid), .axi_arready(h_arready), .axi_rdata(h_rdata), .axi_rresp(h_rresp),
        .axi_rlast(h_rlast), .axi_rvalid(h_rvalid), .axi_rready(h_rready),
        .axi_awaddr(h_awaddr[29:0]), .axi_awlen(h_awlen), .axi_awsize(h_awsize), .axi_awburst(h_awburst),
        .axi_awvalid(h_awvalid), .axi_awready(h_awready), .axi_wdata(h_wdata), .axi_wstrb(h_wstrb),
        .axi_wlast(h_wlast), .axi_wvalid(h_wvalid), .axi_wready(h_wready),
        .axi_bresp(h_bresp), .axi_bvalid(h_bvalid), .axi_bready(h_bready),
        .axi_arid(h_arid), .axi_awid(h_awid), .axi_rid(h_rid), .axi_bid(h_bid),
        .apb_clk(1'b0), .apb_rst_n(1'b0), .apb_sel(1'b0), .apb_enable(1'b0), .apb_addr(8'd0), .apb_write(1'b0),
        .apb_wdata(16'd0), .apb_ready(), .apb_rdata(),
        .mem_cs_n(), .mem_rst_n(), .mem_ck(), .mem_ck_n(), .mem_cke(), .mem_ras_n(), .mem_cas_n(), .mem_we_n(),
        .mem_odt(), .mem_a(), .mem_ba(), .mem_dqs(), .mem_dqs_n(), .mem_dq(), .mem_dm(),
        .dbg_gate_start(1'b0), .dbg_cpd_start(1'b0), .dbg_ddrphy_rst_n(1'b1), .dbg_gpll_scan_rst(1'b0),
        .samp_position_dyn_adj(1'b0), .init_samp_position_even(32'd0), .init_samp_position_odd(32'd0),
        .wrcal_position_dyn_adj(1'b0), .init_wrcal_position(32'd0), .force_read_clk_ctrl(1'b0),
        .init_slip_step(16'd0), .init_read_clk_ctrl(12'd0), .debug_cpd_offset_adj(1'b0), .debug_cpd_offset_dir(1'b0),
        .debug_cpd_offset(10'd0), .ck_dly_en(1'b1), .init_ck_dly_step(8'd0), .dbg_ddrphy_init_fail(), .align_error(),
        .debug_calib_ctrl(), .dbg_slice_status(), .dbg_slice_state(), .debug_data(), .dbg_dll_upd_state(),
        .debug_gpll_dps_phase(), .dbg_rst_dps_state(), .dbg_tran_err_rst_cnt(), .debug_dps_cnt_dir0(),
        .debug_dps_cnt_dir1(), .ck_dly_set_bin(), .debug_rst_state(), .debug_cpd_state());
    logic [1:0] rsync = 0;
    always @(posedge core_clk or negedge por_n) if (!por_n) rsync <= 0; else rsync <= {rsync[0], 1'b1};
    wire rst_n = rsync[1];
    logic [1:0] ready_sync = 0;
    always @(posedge core_clk) ready_sync <= {ready_sync[0], init_done};
    wire mem_ready = ready_sync[1];
    // ---------------- DUT chain ----------------
    logic n_valid = 0, n_write = 0, n_rsp_ready = 0, n_burst = 0;
    logic [31:0] n_addr = 0, n_wdata = 0;
    logic [3:0] n_mask = 0;
    logic [2:0] n_owner = 0;
    wire n_ready, n_rsp_valid, n_rsp_error, n_rsp_last;
    wire [31:0] n_rsp_data;
    wire [2:0] n_rsp_owner;
    wire [3:0] c_awid, c_bid, c_arid, c_rid; wire [31:0] c_awaddr, c_wdata, c_araddr, c_rdata;
    wire [7:0] c_awlen, c_arlen; wire [2:0] c_awsize, c_arsize; wire [1:0] c_awburst, c_arburst, c_bresp, c_rresp;
    wire [3:0] c_wstrb;
    wire c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready, c_arvalid, c_arready, c_rlast, c_rvalid, c_rready;
    soc_cpu_axi_master #(.BurstRead(Burst)) axim(.clk_i(clk), .rst_i(rst),
        .n_valid_i(n_valid), .n_ready_o(n_ready), .n_addr_i(n_addr), .n_data_i(n_wdata), .n_write_i(n_write),
        .n_mask_i(n_mask), .n_owner_i(n_owner), .n_src_i(1'b0), .n_burst_i(n_burst), .n_src_o(), .n_last_o(n_rsp_last),
        .idle_o(), .n_valid_o(n_rsp_valid), .n_ready_i(n_rsp_ready),
        .n_data_o(n_rsp_data), .n_error_o(n_rsp_error), .n_owner_o(n_rsp_owner),
        .m_awid(c_awid), .m_awaddr(c_awaddr), .m_awlen(c_awlen), .m_awsize(c_awsize), .m_awburst(c_awburst),
        .m_awvalid(c_awvalid), .m_awready(c_awready), .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wlast(c_wlast),
        .m_wvalid(c_wvalid), .m_wready(c_wready), .m_bid(c_bid), .m_bresp(c_bresp), .m_bvalid(c_bvalid), .m_bready(c_bready),
        .m_arid(c_arid), .m_araddr(c_araddr), .m_arlen(c_arlen), .m_arsize(c_arsize), .m_arburst(c_arburst),
        .m_arvalid(c_arvalid), .m_arready(c_arready), .m_rid(c_rid), .m_rdata(c_rdata), .m_rresp(c_rresp),
        .m_rlast(c_rlast), .m_rvalid(c_rvalid), .m_rready(c_rready));
    wire [95:0] l_awaddr, l_wdata, l_araddr, l_rdata; wire [11:0] l_wstrb; wire [5:0] l_bresp, l_rresp;
    wire [2:0] l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;
    wire [3:0] d_awid, d_bid, d_arid, d_rid; wire [31:0] d_awaddr, d_wdata, d_araddr, d_rdata;
    wire [7:0] d_awlen, d_arlen; wire [2:0] d_awsize, d_arsize; wire [1:0] d_awburst, d_arburst, d_bresp, d_rresp;
    wire [3:0] d_wstrb;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready, d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    // BURST_DESIGN 4.2 matrix: the TB can drive the fabric AR/R directly (master idle, inj_on); pass-through otherwise
    logic inj_on = 0, inj_arvalid = 0, inj_rready = 0;
    logic [3:0] inj_arid = 0; logic [31:0] inj_araddr = 0; logic [7:0] inj_arlen = 0;
    logic [2:0] inj_arsize = 2; logic [1:0] inj_arburst = 1;
    wire f_arready, f_rvalid;
    assign c_arready = f_arready && !inj_on;
    assign c_rvalid = f_rvalid && !inj_on;
    soc_axi_fabric #(.BurstRead(Burst)) fab(.clk_i(clk), .rst_i(rst),
        .s_awid(c_awid), .s_awaddr(c_awaddr), .s_awlen(c_awlen), .s_awsize(c_awsize), .s_awburst(c_awburst),
        .s_awvalid(c_awvalid), .s_awready(c_awready), .s_wdata(c_wdata), .s_wstrb(c_wstrb), .s_wlast(c_wlast),
        .s_wvalid(c_wvalid), .s_wready(c_wready), .s_bid(c_bid), .s_bresp(c_bresp), .s_bvalid(c_bvalid), .s_bready(c_bready),
        .s_arid(inj_on ? inj_arid : c_arid), .s_araddr(inj_on ? inj_araddr : c_araddr),
        .s_arlen(inj_on ? inj_arlen : c_arlen), .s_arsize(inj_on ? inj_arsize : c_arsize),
        .s_arburst(inj_on ? inj_arburst : c_arburst), .s_arvalid(inj_on ? inj_arvalid : c_arvalid), .s_arready(f_arready),
        .s_rid(c_rid), .s_rdata(c_rdata), .s_rresp(c_rresp),
        .s_rlast(c_rlast), .s_rvalid(f_rvalid), .s_rready(inj_on ? inj_rready : c_rready),
        .l_awaddr(l_awaddr), .l_awvalid(l_awvalid), .l_awready(l_awready), .l_wdata(l_wdata), .l_wstrb(l_wstrb),
        .l_wvalid(l_wvalid), .l_wready(l_wready), .l_bresp(l_bresp), .l_bvalid(l_bvalid), .l_bready(l_bready),
        .l_araddr(l_araddr), .l_arvalid(l_arvalid), .l_arready(l_arready), .l_rdata(l_rdata), .l_rresp(l_rresp),
        .l_rvalid(l_rvalid), .l_rready(l_rready),
        .d_awid(d_awid), .d_awaddr(d_awaddr), .d_awlen(d_awlen), .d_awsize(d_awsize), .d_awburst(d_awburst),
        .d_awvalid(d_awvalid), .d_awready(d_awready), .d_wdata(d_wdata), .d_wstrb(d_wstrb), .d_wlast(d_wlast),
        .d_wvalid(d_wvalid), .d_wready(d_wready), .d_bid(d_bid), .d_bresp(d_bresp), .d_bvalid(d_bvalid), .d_bready(d_bready),
        .d_arid(d_arid), .d_araddr(d_araddr), .d_arlen(d_arlen), .d_arsize(d_arsize), .d_arburst(d_arburst),
        .d_arvalid(d_arvalid), .d_arready(d_arready), .d_rid(d_rid), .d_rdata(d_rdata), .d_rresp(d_rresp),
        .d_rlast(d_rlast), .d_rvalid(d_rvalid), .d_rready(d_rready));
    // two native targets behind soc_axil_native (bench-like L0 and npu-like L1)
    for (genvar t = 0; t < 2; t++) begin : gen_native
        wire req, write, rsp_ready; wire [31:0] addr, wdata; wire [3:0] mask; wire [2:0] owner;
        logic ready = 0, valid = 0, error = 0; logic [31:0] data = 0;
        soc_axil_native shim(.clk_i(clk), .rst_i(rst),
            .s_awaddr(l_awaddr[t*32 +: 32]), .s_awvalid(l_awvalid[t]), .s_awready(l_awready[t]),
            .s_wdata(l_wdata[t*32 +: 32]), .s_wstrb(l_wstrb[t*4 +: 4]), .s_wvalid(l_wvalid[t]), .s_wready(l_wready[t]),
            .s_bresp(l_bresp[t*2 +: 2]), .s_bvalid(l_bvalid[t]), .s_bready(l_bready[t]),
            .s_araddr(l_araddr[t*32 +: 32]), .s_arvalid(l_arvalid[t]), .s_arready(l_arready[t]),
            .s_rdata(l_rdata[t*32 +: 32]), .s_rresp(l_rresp[t*2 +: 2]), .s_rvalid(l_rvalid[t]), .s_rready(l_rready[t]),
            .n_valid_o(req), .n_ready_i(ready), .n_addr_o(addr), .n_data_o(wdata), .n_write_o(write),
            .n_mask_o(mask), .n_owner_o(owner), .n_valid_i(valid), .n_ready_o(rsp_ready), .n_data_i(data), .n_error_i(error));
        // native slave model: word memory, error when addr[7:4]==4'hf; random accept and response latency
        logic [31:0] mem [bit [31:0]];
        integer lat;
        always @(posedge clk) begin
            if (rst) begin ready <= 0; valid <= 0; end
            else begin
                if (valid && rsp_ready) valid <= 0;
                ready <= !valid && ($urandom % 4 != 0);
                if (req && ready) begin
                    lat = $urandom % 6;
                    repeat (lat) @(posedge clk);
                    error <= addr[7:4] == 4'hf;
                    if (!write) data <= mem.exists({addr[31:2], 2'b0}) ? mem[{addr[31:2], 2'b0}] : 32'hdead0000 | addr[15:0];
                    else begin
                        data <= 0;
                        if (addr[7:4] != 4'hf) begin
                            logic [31:0] w;
                            w = mem.exists({addr[31:2], 2'b0}) ? mem[{addr[31:2], 2'b0}] : 32'hdead0000 | {addr[15:2], 2'b0};
                            for (int b = 0; b < 4; b++) if (mask[b]) w[b*8 +: 8] = wdata[b*8 +: 8];
                            mem[{addr[31:2], 2'b0}] = w;
                        end
                    end
                    if (owner !== 0 || (!write && mask !== 0)) begin $display("NATIVE_FIELD_ERROR"); errors++; end
                    // decode check: L0 owns bench_io space, L1 the NPU window
                    if (t == 0 ? !(addr[31:13] == (32'h40000000 >> 13) || addr[31:2] == (32'h80007fe0 >> 2))
                               : !(addr >= 32'h40002000 && addr < 32'h4000b000)) begin
                        $display("NATIVE_DECODE_ERROR target=%0d addr=%h", t, addr); errors++;
                    end
                    valid <= 1; ready <= 0;
                end
            end
        end
    end
    logic done_pulse = 0;
    wire irq;
    soc_ctrl #(.DdrBytes(DdrBytes)) ctrl(.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[95:64]), .s_awvalid(l_awvalid[2]), .s_awready(l_awready[2]),
        .s_wdata(l_wdata[95:64]), .s_wstrb(l_wstrb[11:8]), .s_wvalid(l_wvalid[2]), .s_wready(l_wready[2]),
        .s_bresp(l_bresp[5:4]), .s_bvalid(l_bvalid[2]), .s_bready(l_bready[2]),
        .s_araddr(l_araddr[95:64]), .s_arvalid(l_arvalid[2]), .s_arready(l_arready[2]),
        .s_rdata(l_rdata[95:64]), .s_rresp(l_rresp[5:4]), .s_rvalid(l_rvalid[2]), .s_rready(l_rready[2]),
        .npu_done_i(done_pulse), .ddr_ready_i(1'b1), .irq_o(irq));
    wire [31:0] b_awaddr, b_araddr; wire [7:0] b_awlen, b_arlen; wire [2:0] b_awsize, b_arsize;
    wire [1:0] b_awburst, b_arburst, b_bresp, b_rresp; wire [255:0] b_wdata, b_rdata; wire [31:0] b_wstrb;
    wire b_awvalid, b_awready, b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_arvalid, b_arready, b_rlast, b_rvalid, b_rready;
    // line buffer window = first 8 MiB (the CPU random region); the S0 region at +16 MiB is outside it
    localparam logic [31:0] LbLimit = 32'hc0800000;
    soc_ddr_bridge #(.DdrBytes(DdrBytes), .LineBuf(LineBuf), .BurstRead(Burst), .LineBufLimit(LbLimit)) ddrb(.clk_c(clk), .rst_c(rst),
        .s_awid(d_awid), .s_awaddr(d_awaddr), .s_awlen(d_awlen), .s_awsize(d_awsize), .s_awburst(d_awburst),
        .s_awvalid(d_awvalid), .s_awready(d_awready), .s_wdata(d_wdata), .s_wstrb(d_wstrb), .s_wlast(d_wlast),
        .s_wvalid(d_wvalid), .s_wready(d_wready), .s_bid(d_bid), .s_bresp(d_bresp), .s_bvalid(d_bvalid), .s_bready(d_bready),
        .s_arid(d_arid), .s_araddr(d_araddr), .s_arlen(d_arlen), .s_arsize(d_arsize), .s_arburst(d_arburst),
        .s_arvalid(d_arvalid), .s_arready(d_arready), .s_rid(d_rid), .s_rdata(d_rdata), .s_rresp(d_rresp),
        .s_rlast(d_rlast), .s_rvalid(d_rvalid), .s_rready(d_rready),
        .clk_n(core_clk), .rst_n_n(rst_n), .mem_ready_n(mem_ready),
        .m_awaddr(b_awaddr), .m_awlen(b_awlen), .m_awsize(b_awsize), .m_awburst(b_awburst), .m_awvalid(b_awvalid),
        .m_awready(b_awready), .m_wdata(b_wdata), .m_wstrb(b_wstrb), .m_wlast(b_wlast), .m_wvalid(b_wvalid),
        .m_wready(b_wready), .m_bresp(b_bresp), .m_bvalid(b_bvalid), .m_bready(b_bready),
        .m_araddr(b_araddr), .m_arlen(b_arlen), .m_arsize(b_arsize), .m_arburst(b_arburst), .m_arvalid(b_arvalid),
        .m_arready(b_arready), .m_rdata(b_rdata), .m_rresp(b_rresp), .m_rlast(b_rlast), .m_rvalid(b_rvalid), .m_rready(b_rready));
    // burst master (S0): v5_wdma style, ID 0, INCR, SIZE 5, LEN<=15, no 4 KiB crossing, RREADY=BREADY=1
    logic [31:0] w0_awaddr = 0, w0_araddr = 0; logic [7:0] w0_awlen = 0, w0_arlen = 0;
    logic w0_awvalid = 0, w0_wvalid = 0, w0_wlast = 0, w0_arvalid = 0;
    logic [255:0] w0_wdata = 0; logic [31:0] w0_wstrb = 0;
    wire w0_awready, w0_wready, w0_bvalid, w0_arready, w0_rvalid, w0_rlast; wire [1:0] w0_bresp, w0_rresp;
    wire [255:0] a_rdata; wire [1:0] a_rresp, a_bresp, a_rvalid, a_bvalid; wire a_rlast;
    soc_ddr_arbiter arb(.clk(core_clk), .rst_n(rst_n),
        .s_awaddr({b_awaddr, w0_awaddr}), .s_awlen({b_awlen, w0_awlen}), .s_awsize({b_awsize, 3'd5}),
        .s_awburst({b_awburst, 2'b01}), .s_awvalid({b_awvalid, w0_awvalid}), .s_awready({b_awready, w0_awready}),
        .s_wdata({b_wdata, w0_wdata}), .s_wstrb({b_wstrb, w0_wstrb}), .s_wlast({b_wlast, w0_wlast}),
        .s_wvalid({b_wvalid, w0_wvalid}), .s_wready({b_wready, w0_wready}),
        .s_bresp(a_bresp), .s_bvalid(a_bvalid), .s_bready({b_bready, 1'b1}),
        .s_araddr({b_araddr, w0_araddr}), .s_arlen({b_arlen, w0_arlen}), .s_arsize({b_arsize, 3'd5}),
        .s_arburst({b_arburst, 2'b01}), .s_arvalid({b_arvalid, w0_arvalid}), .s_arready({b_arready, w0_arready}),
        .s_rdata(a_rdata), .s_rresp(a_rresp), .s_rlast(a_rlast), .s_rvalid(a_rvalid), .s_rready({b_rready, 1'b1}),
        .m_awaddr(h_awaddr), .m_awlen(h_awlen), .m_awsize(h_awsize), .m_awburst(h_awburst), .m_awvalid(h_awvalid),
        .m_awready(h_awready), .m_wdata(h_wdata), .m_wstrb(h_wstrb), .m_wlast(h_wlast), .m_wvalid(h_wvalid),
        .m_wready(h_wready), .m_bresp(h_bresp), .m_bvalid(h_bvalid), .m_bready(h_bready),
        .m_araddr(h_araddr), .m_arlen(h_arlen), .m_arsize(h_arsize), .m_arburst(h_arburst), .m_arvalid(h_arvalid),
        .m_arready(h_arready), .m_rdata(h_rdata), .m_rresp(h_rresp), .m_rlast(h_rlast), .m_rvalid(h_rvalid),
        .m_rready(h_rready), .m_awid(h_awid), .m_arid(h_arid));
    assign b_rdata = a_rdata, b_rresp = a_rresp, b_rlast = a_rlast, b_rvalid = a_rvalid[1];
    assign b_bresp = a_bresp, b_bvalid = a_bvalid[1];
    assign w0_rvalid = a_rvalid[0], w0_rlast = a_rlast, w0_rresp = a_rresp, w0_bvalid = a_bvalid[0], w0_bresp = a_bresp;
    // ---------------- reference DDR image (bytes), shared by both masters ----------------
    logic [7:0] ref_ddr [bit [31:0]];
    function automatic logic [7:0] rb(input logic [31:0] a); return ref_ddr.exists(a) ? ref_ddr[a] : 8'h00; endfunction
    // ---------------- S0 burst traffic (core clock), region 0x0100_0000.. ----------------
    integer s0_bursts = 0, s0_beats_checked = 0, s0_run = 1;
    bit s0_hold = 0, s0_idle = 0;   // directed S0 writes (line buffer tests) own the S0 port while held
    logic [31:0] rq_addr [$]; integer rq_len [$];
    function automatic logic [255:0] s0_pattern(input logic [31:0] line, input integer salt);
        logic [255:0] v; for (int i = 0; i < 8; i++) v[i*32 +: 32] = {line[23:5], 5'(i)} ^ (salt * 32'h9e3779b1); return v;
    endfunction
    initial begin : s0
        @(posedge mem_ready);
        while (s0_run) begin
            logic [31:0] base; integer len, gap, nrd;
            if (s0_hold) begin s0_idle = 1; wait (!s0_hold); s0_idle = 0; end
            base = 32'h01000000 + (($urandom % 8192) << 5);
            len = $urandom % 16;
            if (base[11:5] + len > 127) len = 127 - base[11:5];
            // write burst; AW and W independent, W beats with random gaps
            @(posedge core_clk); w0_awaddr <= base; w0_awlen <= len; w0_awvalid <= 1;
            fork
                begin do @(posedge core_clk); while (!(w0_awvalid && w0_awready)); w0_awvalid <= 0; end
                begin
                    for (int b = 0; b <= len; b++) begin
                        logic [255:0] d; logic [31:0] s;
                        d = s0_pattern(base + 32*b, s0_bursts); s = ($urandom % 5 == 0) ? $urandom : 32'hffffffff;
                        gap = $urandom % 3; repeat (gap) @(posedge core_clk);
                        w0_wdata <= d; w0_wstrb <= s; w0_wlast <= b == len; w0_wvalid <= 1;
                        do @(posedge core_clk); while (!(w0_wvalid && w0_wready));
                        for (int k = 0; k < 32; k++) if (s[k]) ref_ddr[base + 32*b + k] = d[k*8 +: 8];
                        w0_wvalid <= 0;
                    end
                end
            join
            do @(posedge core_clk); while (!w0_bvalid);
            if (w0_bresp != 0) begin $display("S0_BRESP"); errors++; end
            // up to 4 outstanding read bursts of written lines, checked in order
            nrd = 1 + $urandom % 4;
            fork
                begin
                    for (int r = 0; r < nrd; r++) begin
                        logic [31:0] a; integer l;
                        a = base; l = len;
                        rq_addr.push_back(a); rq_len.push_back(l);
                        @(posedge core_clk); w0_araddr <= a; w0_arlen <= l; w0_arvalid <= 1;
                        do @(posedge core_clk); while (!(w0_arvalid && w0_arready));
                        w0_arvalid <= 0;
                    end
                end
                begin
                    for (int r = 0; r < nrd; r++) begin
                        logic [31:0] a; integer l;
                        wait (rq_addr.size() > 0);
                        a = rq_addr.pop_front(); l = rq_len.pop_front();
                        for (int b = 0; b <= l; b++) begin
                            do @(posedge core_clk); while (!w0_rvalid);
                            for (int k = 0; k < 32; k++) if (a_rdata[k*8 +: 8] !== rb(a + 32*b + k)) begin
                                $display("S0_READ_MISMATCH a=%h beat=%0d byte=%0d got=%h exp=%h", a, b, k, a_rdata[k*8 +: 8], rb(a + 32*b + k));
                                errors++; break;
                            end
                            if (w0_rlast !== (b == l)) begin $display("S0_RLAST"); errors++; end
                            s0_beats_checked++;
                        end
                    end
                end
            join
            s0_bursts++;
        end
    end
    // one full-line S0 write (DDR offset), as an NPU DMA would do it; S0 random traffic must be held
    task automatic s0_write_line(input logic [31:0] off, input logic [255:0] d);
        @(posedge core_clk); w0_awaddr <= off; w0_awlen <= 0; w0_awvalid <= 1;
        w0_wdata <= d; w0_wstrb <= '1; w0_wlast <= 1; w0_wvalid <= 1;
        fork
            begin do @(posedge core_clk); while (!(w0_awvalid && w0_awready)); w0_awvalid <= 0; end
            begin do @(posedge core_clk); while (!(w0_wvalid && w0_wready)); w0_wvalid <= 0; end
        join
        do @(posedge core_clk); while (!w0_bvalid);
        if (w0_bresp != 0) begin $display("S0_DIRECTED_BRESP"); errors++; end
        for (int k = 0; k < 32; k++) ref_ddr[off + k] = d[k*8 +: 8];
    endtask
    // ---------------- CPU native driver ----------------
    integer n_ok = 0, n_err = 0, n_ddr = 0, n_lite = 0;
    task automatic cpu_op(input logic [31:0] a, input logic w, input logic [31:0] d, input logic [3:0] m,
                          output logic [31:0] rdata, output logic err);
        logic [2:0] o;
        o = $urandom;
        @(negedge clk);
        n_valid = 1; n_addr = a; n_write = w; n_wdata = d; n_mask = w ? m : 4'b0; n_owner = o;
        do @(posedge clk); while (!n_ready);
        @(negedge clk); n_valid = 0;
        n_rsp_ready = 0;
        do begin
            @(negedge clk);
            n_rsp_ready = $urandom % 3 != 0;
            @(posedge clk);
        end while (!(n_rsp_valid && n_rsp_ready));
        rdata = n_rsp_data; err = n_rsp_error;
        if (n_rsp_owner !== o) begin $display("OWNER_MISMATCH"); errors++; end
        @(negedge clk); n_rsp_ready = 0;
    endtask
    // BurstRead: one line read (a must be line aligned) -> 8 native responses, random response backpressure
    integer bursts = 0, burst_bp = 0, ddr_reads = 0;
    always @(posedge core_clk) if (b_arvalid && b_arready) ddr_reads++;
    task automatic cpu_burst(input logic [31:0] a, output logic [31:0] rd [8], output logic [7:0] er);
        logic [2:0] o;
        o = $urandom;
        @(negedge clk);
        n_valid = 1; n_addr = a; n_write = 0; n_wdata = 0; n_mask = 0; n_owner = o; n_burst = 1;
        do @(posedge clk); while (!n_ready);
        @(negedge clk); n_valid = 0; n_burst = 0;
        for (int k = 0; k < 8; k++) begin
            n_rsp_ready = 0;
            do begin
                @(negedge clk);
                n_rsp_ready = $urandom % 3 != 0;
                @(posedge clk);
                if (n_rsp_valid && !n_rsp_ready) burst_bp++;
            end while (!(n_rsp_valid && n_rsp_ready));
            rd[k] = n_rsp_data; er[k] = n_rsp_error;
            if (n_rsp_owner !== o) begin $display("BURST_OWNER k=%0d", k); errors++; end
            if (n_rsp_last !== (k == 7)) begin $display("BURST_LAST k=%0d last=%b", k, n_rsp_last); errors++; end
        end
        @(negedge clk); n_rsp_ready = 0;
        bursts++;
    endtask
    // a CPU-visible word at DDR offset o from the reference image
    function automatic logic [31:0] ref_word(input logic [31:0] o);
        return {rb({o[31:2], 2'd3}), rb({o[31:2], 2'd2}), rb({o[31:2], 2'd1}), rb({o[31:2], 2'd0})};
    endfunction
    // burst of the line at DDR offset o, checked word by word (exact = CPU-private line; else only "no error")
    task automatic burst_check(input string what, input logic [31:0] o, input logic exact, input logic exp_err);
        logic [31:0] rd [8]; logic [7:0] er;
        cpu_burst(32'hc0000000 + {o[31:5], 5'b0}, rd, er);
        for (int k = 0; k < 8; k++)
            if (exact || exp_err) check(what, rd[k], ref_word({o[31:5], 5'b0} + 4 * k), er[k], exp_err);
            else if (er[k]) begin $display("%s err k=%0d", what, k); errors++; end
    endtask
    // drive the fabric AR directly (master idle) and collect every R beat up to RLAST
    integer inj_cases = 0;
    logic [31:0] inj_last_data = 0;
    task automatic inj_read(input string what, input logic [31:0] a, input logic [7:0] len, input logic [2:0] size,
                            input logic [1:0] burst, input logic [1:0] exp_resp, input integer exp_ddr);
        integer n, d0; logic [3:0] id; logic last;
        id = $urandom; d0 = ddr_reads; n = 0; last = 0;
        @(negedge clk);
        inj_on = 1; inj_arid = id; inj_araddr = a; inj_arlen = len; inj_arsize = size; inj_arburst = burst; inj_arvalid = 1;
        do @(posedge clk); while (!f_arready);
        @(negedge clk); inj_arvalid = 0;
        while (!last && n < 300) begin
            @(negedge clk); inj_rready = $urandom % 2;
            @(posedge clk);
            if (f_rvalid && inj_rready) begin
                if (c_rid !== id || c_rresp !== exp_resp) begin
                    $display("INJ %s beat=%0d rid=%h/%h rresp=%0d/%0d", what, n, c_rid, id, c_rresp, exp_resp); errors++;
                end
                if (exp_resp != 0 && c_rdata !== 0) begin $display("INJ %s beat=%0d data=%h", what, n, c_rdata); errors++; end
                if (exp_resp == 0 && a[31:30] == 2'b11 && c_rdata !== ref_word(a - 32'hc0000000 + 4 * n)) begin
                    $display("INJ %s beat=%0d data=%h exp=%h", what, n, c_rdata, ref_word(a - 32'hc0000000 + 4 * n)); errors++;
                end
                inj_last_data = c_rdata;
                last = c_rlast; n++;
            end
        end
        @(negedge clk); inj_rready = 0; inj_on = 0;
        repeat (40) @(posedge clk);      // let a stray DDR read show up in the count
        if (n != len + 1) begin $display("INJ %s beats=%0d exp=%0d", what, n, len + 1); errors++; end
        if (ddr_reads - d0 != exp_ddr) begin $display("INJ %s ddr_reads=%0d exp=%0d", what, ddr_reads - d0, exp_ddr); errors++; end
        inj_cases++;
    endtask
    task automatic burst_directed();
        logic [31:0] r; logic err; integer h;
        // section 4.2 matrix (F = fabric, B = bridge); DDR window here: 0xC000_0000 + 32 MiB
        inj_read("F1_len0", 32'h4000c000, 0, 2, 1, 2'b11, 0);
        inj_read("F1_len3", 32'h4000c000, 3, 2, 1, 2'b11, 0);
        inj_read("F1_len255", 32'h4000c040, 255, 2, 1, 2'b11, 0);
        inj_read("F2_len1", 32'h4000b000, 1, 2, 1, 2'b10, 0);
        inj_read("F2_len7", 32'h4000b000, 7, 2, 1, 2'b10, 0);
        inj_read("F3_len0_fixed_size0", 32'h4000b000, 0, 0, 0, 2'b00, 0);
        if (inj_last_data !== 32'h534f4231) begin $display("F3 soc_id %h", inj_last_data); errors++; end
        inj_read("B1_len0", 32'hc0000000 + DdrBytes, 0, 2, 1, 2'b11, 0);
        inj_read("B1_len7", 32'hc0000000 + DdrBytes, 7, 2, 1, 2'b11, 0);
        inj_read("B1_len255", 32'hc0000000 + DdrBytes + 32'h40, 255, 2, 1, 2'b11, 0);
        inj_read("B2_size3", 32'hc0900100, 0, 3, 1, 2'b10, 0);
        inj_read("B2_wrap", 32'hc0900100, 0, 2, 2, 2'b10, 0);
        inj_read("B2_rsvd", 32'hc0900100, 0, 2, 3, 2'b10, 0);
        inj_read("B3_fixed_size0", 32'hc0900104, 0, 0, 0, 2'b00, 1);
        inj_read("B4_burst", 32'hc0900100, 7, 2, 1, 2'b00, 1);
        inj_read("B5_len1", 32'hc0900100, 1, 2, 1, 2'b10, 0);
        inj_read("B5_len6", 32'hc0900100, 6, 2, 1, 2'b10, 0);
        inj_read("B5_len8", 32'hc0900100, 8, 2, 1, 2'b10, 0);
        inj_read("B5_len255", 32'hc0900100, 255, 2, 1, 2'b10, 0);
        inj_read("B5_size1", 32'hc0900100, 7, 1, 1, 2'b10, 0);
        inj_read("B5_fixed", 32'hc0900100, 7, 2, 0, 2'b10, 0);
        inj_read("B5_wrap", 32'hc0900100, 7, 2, 2, 2'b10, 0);
        inj_read("B5_unaligned", 32'hc0900104, 7, 2, 1, 2'b10, 0);
        // the master's own bursts; Q3: a burst neither hits nor fills the line buffer, single reads keep their rules
        burst_check("burst_in_win", 32'h00000100, 1, 0);
        burst_check("burst_out_win", 32'h00900200, 1, 0);
        if (LineBuf) begin
            cpu_op(32'hc0004000, 0, 0, 0, r, err); check("lbq_fill_a", r, ref_word(32'h00004000), err, 0);
            h = lb_hits; burst_check("lbq_burst_a", 32'h00004000, 1, 0);
            if (lb_hits != h) begin $display("LBQ_BURST_HIT"); errors++; end
            burst_check("lbq_burst_b", 32'h00005000, 1, 0);       // must not replace A
            h = lb_hits; cpu_op(32'hc0004004, 0, 0, 0, r, err); check("lbq_a_still", r, ref_word(32'h00004004), err, 0);
            if (lb_hits != h + 1) begin $display("LBQ_BURST_REPLACED"); errors++; end
            h = lb_hits; cpu_op(32'hc0005004, 0, 0, 0, r, err); check("lbq_b_not_filled", r, ref_word(32'h00005004), err, 0);
            if (lb_hits != h) begin $display("LBQ_BURST_FILLED"); errors++; end
        end
    endtask
    logic [31:0] lite_ref [bit [31:0]];
    function automatic logic [31:0] lite_word(input logic [31:0] a);
        return lite_ref.exists(a) ? lite_ref[a] : 32'hdead0000 | a[15:0];
    endfunction
    task automatic check(input string what, input logic [31:0] got, exp, input logic gerr, eerr);
        if (gerr !== eerr || (!eerr && got !== exp)) begin
            $display("CHECK_FAIL %s got=%h err=%b exp=%h err=%b", what, got, gerr, exp, eerr); errors++;
        end else if (eerr) n_err++; else n_ok++;
    endtask
    // ---------------- CPU-only reset (BURST_DESIGN 4.10 R1; +rst_tests=1) ----------------
    // rst rises while a CPU transaction is in flight; clk, core clock, DDR reset and mem_ready keep running.
    // kind 0: read, bridge CPU side just entered CReq (DDR side may not have seen the request yet; an AR waiting
    // upstream is not reachable here: the fabric and an idle bridge accept AR at once); 1: read, bridge DDR side in NRead; 2: write, DDR side in NWrite;
    // 3: read response held in the master. A write cut by the reset may land (old address, old data) or not.
    // Burst: 4: burst, DDR side in NRead; 5: burst, bridge CPU side presenting beat k = 2*dly + rep%2.
    integer rst_tests = 0, rst_cases [6] = '{0, 0, 0, 0, 0, 0}, rst_missed = 0, rst_ddr_pending = 0;
    task automatic reset_tests();
        logic [31:0] r, off, d, e_old, e_new, o0; logic err, hit;
        logic [31:0] brd [8]; logic [7:0] ber;
        for (int rep = 0; rep < 3; rep++) for (int kind = 0; kind < (Burst ? 6 : 4); kind++) for (int dly = 0; dly < 4; dly++) begin
            off = 32'h00123440 + 32 * (24 * rep + 4 * kind + dly) + 4 * ($urandom % 8);
            d = $urandom;
            e_old = {rb(off + 3), rb(off + 2), rb(off + 1), rb(off)};
            hit = 0;
            fork
                if (kind >= 4) cpu_burst(32'hc0000000 + {off[31:5], 5'b0}, brd, ber);
                else cpu_op(32'hc0000000 + off, kind == 2, d, 4'hf, r, err);
                begin
                    case (kind)
                        4: do @(posedge core_clk); while (!(ddrb.nst == 2));
                        5: do @(posedge clk); while (!(ddrb.cst == 3 && ddrb.burst_q && ddrb.bcnt_q == 2 * dly + rep % 2));
                        0: do @(posedge clk); while (!(ddrb.cst == 2 && !ddrb.write_q));
                        1: do @(posedge core_clk); while (!(ddrb.nst == 2));
                        2: do @(posedge core_clk); while (!(ddrb.nst == 1));
                        default: do @(posedge clk); while (!(n_rsp_valid && !n_rsp_ready));
                    endcase
                    if (kind == 1 || kind == 2 || kind == 4) repeat (dly) @(posedge core_clk);
                    else if (kind != 5) repeat (dly) @(posedge clk);
                    hit = 1;
                end
            join_any
            disable fork;
            @(negedge clk); n_valid = 0; n_rsp_ready = 0; n_burst = 0;
            if (!hit) begin rst_missed++; continue; end
            rst = 1;
            @(posedge clk);
            if (ddrb.ar_v || ddrb.aw_v || ddrb.w_v) rst_ddr_pending++;
            rst_cases[kind]++;
            repeat (3) @(posedge clk);
            @(negedge clk); rst = 0;
            // the cut write: either landed whole at its own address or not at all
            if (kind == 2) begin
                cpu_op(32'hc0000000 + off, 0, 0, 0, r, err);
                if (err || (r !== e_old && r !== d)) begin
                    $display("RST_WRITE got=%h old=%h new=%h err=%b", r, e_old, d, err); errors++;
                end
                for (int b = 0; b < 4; b++) ref_ddr[{off[31:2], 2'(b)}] = r[b*8 +: 8];
            end
            // nothing else changed: the transaction's line and DDR offset 0 (where cleared hold registers point)
            for (int k = 0; k < 8; k++) begin
                o0 = {off[31:5], 5'b0} + 4 * k;
                cpu_op(32'hc0000000 + o0, 0, 0, 0, r, err); check("rst_line", r, {rb(o0 + 3), rb(o0 + 2), rb(o0 + 1), rb(o0)}, err, 0);
                cpu_op(32'hc0000000 + 4 * k, 0, 0, 0, r, err); check("rst_off0", r, {rb(4 * k + 3), rb(4 * k + 2), rb(4 * k + 1), rb(4 * k)}, err, 0);
            end
            if (Burst) burst_check("rst_burst_after", off, 1, 0);      // R2
        end
        $display("RESET_COV kind0=%0d kind1=%0d kind2=%0d kind3=%0d kind4=%0d kind5=%0d missed=%0d ddr_valid_pending=%0d",
                 rst_cases[0], rst_cases[1], rst_cases[2], rst_cases[3], rst_cases[4], rst_cases[5], rst_missed, rst_ddr_pending);
        if (rst_cases[0] == 0 || rst_cases[1] == 0 || rst_cases[2] == 0 || rst_cases[3] == 0 || rst_ddr_pending == 0 ||
            (Burst && (rst_cases[4] == 0 || rst_cases[5] < 8))) begin
            $display("RESET_COVERAGE_HOLE"); errors++;
        end
    endtask
    initial begin : cpu
        logic [31:0] r, a, d, e; logic err; logic [3:0] m;
        if (!$value$plusargs("rst_tests=%d", rst_tests)) rst_tests = 0;
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        if (!$value$plusargs("ops=%d", ops)) ops = 3000;
        void'($urandom(seed));
        repeat (5) @(posedge ref_clk); por_n = 1;
        repeat (10) @(posedge clk); rst = 0;
        // DDR not ready yet: SLVERR without touching the bus
        cpu_op(32'hc0000040, 0, 0, 0, r, err); check("ddr_not_ready", r, 0, err, 1);
        if (Burst) begin
            logic [31:0] rd [8]; logic [7:0] er;
            cpu_burst(32'hc0000040, rd, er);
            for (int k = 0; k < 8; k++) check("ddr_not_ready_burst", rd[k], 0, er[k], 1);
        end
        // unmapped SoC window
        cpu_op(32'h4000c000, 0, 0, 0, r, err); check("decerr_rd", r, 0, err, 1);
        cpu_op(32'h4000f000, 1, 32'h1, 4'hf, r, err); check("decerr_wr", r, 0, err, 1);
        // soc_ctrl
        cpu_op(32'h4000b000, 0, 0, 0, r, err); check("soc_id", r, 32'h534f4231, err, 0);
        cpu_op(32'h4000b014, 0, 0, 0, r, err); check("ddr_bytes", r, DdrBytes, err, 0);
        cpu_op(32'h4000b008, 1, 1, 4'hf, r, err); check("irq_en", r, 0, err, 0);
        cpu_op(32'h4000b008, 1, 1, 4'h1, r, err); check("irq_en_badstrb", r, 0, err, 1);
        cpu_op(32'h4000b000, 1, 1, 4'hf, r, err); check("ro_write", r, 0, err, 1);
        cpu_op(32'h4000b0f0, 0, 0, 0, r, err); check("ctrl_unmapped", r, 0, err, 1);
        if (irq) begin $display("IRQ_EARLY"); errors++; end
        @(posedge clk); done_pulse <= 1; @(posedge clk); done_pulse <= 0; @(posedge clk);
        if (!irq) begin $display("IRQ_MISSING"); errors++; end
        cpu_op(32'h4000b004, 0, 0, 0, r, err); check("pending", r, 1, err, 0);
        // W1C racing a new event: set wins
        fork
            cpu_op(32'h4000b004, 1, 1, 4'hf, r, err);
            begin wait (ctrl.do_write); done_pulse = 1; @(posedge clk); #1 done_pulse = 0; end
        join
        cpu_op(32'h4000b004, 0, 0, 0, r, err); check("set_wins", r, 1, err, 0);
        cpu_op(32'h4000b004, 1, 1, 4'hf, r, err); check("w1c", r, 0, err, 0);
        cpu_op(32'h4000b004, 0, 0, 0, r, err); check("cleared", r, 0, err, 0);
        if (irq) begin $display("IRQ_STUCK"); errors++; end
        wait (mem_ready); repeat (4) @(posedge clk);
        // DDR out of range
        cpu_op(32'hc0000000 + DdrBytes, 0, 0, 0, r, err); check("ddr_range", r, 0, err, 1);
        // line-fill pattern (exercises the bridge line buffer when LineBuf = 1, plain reads otherwise):
        // 8 sequential word reads of a line, a masked write into it, the 8 reads again (must see the write),
        // and a write to another line in between (must not disturb the buffered line)
        for (int l = 0; l < 96; l++) begin
            logic [31:0] base, other;
            base = (($urandom % 512) << 5); other = base ^ 32'h20;
            for (int k = 0; k < 8; k++) begin
                a = base + 4*k; cpu_op(32'hc0000000 + a, 0, 0, 0, r, err);
                check("fill_rd", r, {rb({a[31:2], 2'd3}), rb({a[31:2], 2'd2}), rb({a[31:2], 2'd1}), rb({a[31:2], 2'd0})}, err, 0);
                if (k == 3) begin
                    m = $urandom; d = $urandom; if (m == 0) m = 4'hf;
                    a = other + 4*($urandom % 8);
                    cpu_op(32'hc0000000 + a, 1, d, m, r, err); check("fill_other_wr", r, 0, err, 0);
                    for (int b = 0; b < 4; b++) if (m[b]) ref_ddr[{a[31:2], 2'(b)}] = d[b*8 +: 8];
                end
            end
            m = $urandom; d = $urandom; if (m == 0) m = 4'h3;
            a = base + 4*($urandom % 8);
            cpu_op(32'hc0000000 + a, 1, d, m, r, err); check("fill_wr", r, 0, err, 0);
            for (int b = 0; b < 4; b++) if (m[b]) ref_ddr[{a[31:2], 2'(b)}] = d[b*8 +: 8];
            for (int k = 0; k < 8; k++) begin
                a = base + 4*k; cpu_op(32'hc0000000 + a, 0, 0, 0, r, err);
                check("refill_rd", r, {rb({a[31:2], 2'd3}), rb({a[31:2], 2'd2}), rb({a[31:2], 2'd1}), rb({a[31:2], 2'd0})}, err, 0);
            end
            n_ddr += 18;
        end
        // line buffer window, boundary, replacement and bypass writes (directed; runs for both LineBuf values)
        if (1) begin
            logic [31:0] e0, h0; integer h;
            // a CPU-visible word: DDR offset o -> expected value from the reference image
            `define EXP(o) {rb((o) + 3), rb((o) + 2), rb((o) + 1), rb((o) + 0)}
            `define RD(o, what) begin cpu_op(32'hc0000000 + (o), 0, 0, 0, r, err); check(what, r, `EXP(o), err, 0); end
            // last line inside the window: 7 hits; first line outside: none
            h = lb_hits; for (int k = 0; k < 8; k++) `RD(32'h007fffe0 + 4*k, "lb_edge_in")
            if (LineBuf && lb_hits - h != 7) begin $display("LB_EDGE_IN hits=%0d", lb_hits - h); errors++; end
            h = lb_hits; for (int k = 0; k < 8; k++) `RD(32'h00800000 + 4*k, "lb_edge_out")
            if (lb_hits != h) begin $display("LB_EDGE_OUT hits=%0d", lb_hits - h); errors++; end
            // replacement: A, B, A again -> the second A read misses
            `RD(32'h00001000, "lb_rep_a") `RD(32'h00002000, "lb_rep_b")
            h = lb_hits; `RD(32'h00001004, "lb_rep_a2")
            if (lb_hits != h) begin $display("LB_REPLACE_HIT"); errors++; end
            // NPU-like S0 write while the CPU last read that line: outside the window the CPU must see it
            s0_hold = 1; wait (s0_idle);
            `RD(32'h00800040, "lb_out_before")
            s0_write_line(32'h00800040, {8{32'h0badf00d}} ^ 256'h1234);
            `RD(32'h00800044, "lb_out_after_s0")
            // inside the window the bridge is required to be the only writer: an S0 write there is NOT seen
            // (proves this test observes the buffer); a CPU write to the line invalidates it again
            `RD(32'h00700000, "lb_in_before")
            e0 = `EXP(32'h00700004);
            s0_write_line(32'h00700000, {8{32'h5eed5eed}});
            cpu_op(32'hc0700004, 0, 0, 0, r, err);
            if (LineBuf ? (r !== e0 || err) : (r !== `EXP(32'h00700004) || err)) begin
                $display("LB_IN_S0 LineBuf=%0d got=%h stale=%h new=%h", LineBuf, r, e0, `EXP(32'h00700004)); errors++;
            end
            cpu_op(32'hc0700008, 1, 32'h0, 4'h0001, r, err); check("lb_in_cpu_wr", r, 0, err, 0);
            ref_ddr[32'h00700008] = 8'h00;
            `RD(32'h00700004, "lb_in_after_cpu_wr")
            s0_hold = 0;
            n_ddr += 26;
            `undef RD
            `undef EXP
        end
        if (Burst) burst_directed();
        // random mix
        for (int i = 0; i < ops; i++) begin
            integer kind; kind = $urandom % 10;
            if (kind < 5) begin // DDR (CPU region 0x0000_0000..0x003F_FFFF and the S0 region read-only)
                logic rd_s0; rd_s0 = $urandom % 4 == 0;
                a = (rd_s0 ? 32'h01000000 + (($urandom % 8192) << 5) + (($urandom % 8) << 2) : (($urandom % 4096) << 2)) + ($urandom % 4);
                if (!rd_s0 && $urandom % 2) begin
                    m = $urandom; d = $urandom;
                    if (m == 0) m = 4'h1;
                    cpu_op(32'hc0000000 + a, 1, d, m, r, err); check("ddr_wr", r, 0, err, 0);
                    for (int b = 0; b < 4; b++) if (m[b]) ref_ddr[{a[31:2], 2'(b)}] = d[b*8 +: 8];
                end else if (Burst && $urandom % 3 == 0) begin
                    burst_check("ddr_burst", a, !rd_s0, 0);
                end else begin
                    cpu_op(32'hc0000000 + a, 0, 0, 0, r, err);
                    e = {rb({a[31:2], 2'd3}), rb({a[31:2], 2'd2}), rb({a[31:2], 2'd1}), rb({a[31:2], 2'd0})};
                    // S0 may be rewriting its region concurrently: only CPU-private reads are exact
                    if (!rd_s0) check("ddr_rd", r, e, err, 0); else if (err) begin $display("S0_REGION_READ_ERR"); errors++; end
                end
                n_ddr++;
            end else begin // bench-like L0 / npu-like L1 native targets
                logic l1; l1 = $urandom % 2;
                a = l1 ? 32'h40002000 + (($urandom % 256) << 2) : (($urandom % 8 == 0) ? 32'h80007fe0 : (($urandom % 512) << 2) | 32'h40000000);
                if ($urandom % 2) begin
                    m = $urandom; d = $urandom; if (m == 0) m = 4'hf;
                    cpu_op(a, 1, d, m, r, err); check("lite_wr", r, 0, err, a[7:4] == 4'hf);
                    if (a[7:4] != 4'hf) begin
                        e = lite_word({a[31:2], 2'b0});
                        for (int b = 0; b < 4; b++) if (m[b]) e[b*8 +: 8] = d[b*8 +: 8];
                        lite_ref[{a[31:2], 2'b0}] = e;
                    end
                end else begin
                    cpu_op(a, 0, 0, 0, r, err); check("lite_rd", r, lite_word({a[31:2], 2'b0}), err, a[7:4] == 4'hf);
                end
                n_lite++;
            end
        end
        if (rst_tests) reset_tests();
        s0_run = 0;
        repeat (2000) @(posedge core_clk);
        $display("SOC_STATS ok=%0d err_expected=%0d ddr=%0d lite=%0d s0_bursts=%0d s0_beats=%0d model_rd=%0d model_wr=%0d max_rd_out=%0d rready_viol=%0d",
            n_ok, n_err, n_ddr, n_lite, s0_bursts, s0_beats_checked, ddr.rd_beats, ddr.wr_beats, ddr.max_rd_out, ddr.rready_viol);
        $display("LINEBUF=%0d hits=%0d", LineBuf, lb_hits);
        if (Burst) $display("BURST bursts=%0d resp_backpressure=%0d inj_cases=%0d", bursts, burst_bp, inj_cases);
        if (Burst && (bursts < ops/20 || burst_bp == 0 || inj_cases != 22)) begin $display("BURST_COVERAGE_HOLE"); errors++; end
        if (errors || ddr.rready_viol || s0_bursts < 10 || n_ddr < ops/4 || (LineBuf && lb_hits < 96*12))
            $fatal(1, "SOC_FAIL errors=%0d", errors);
        $display("SOC_PASS seed=%0d", seed);
        $finish;
    end
    initial begin #50ms; $fatal(1, "SOC_TIMEOUT"); end
    always @(posedge clk) if (!rst && d_arvalid && d_arready && ddrb.ar_ok && ddrb.lb_hit) lb_hits++;
`ifdef P4_PROBE
    // P4: cycle stamps of one DDR read through the chain (request accept -> master AR -> fabric AR to bridge ->
    // bridge R -> fabric R -> master response); printed for line-buffer hits only
    integer cyc = 0, t_acc, t_mar, t_dar, t_dr, t_sr, nprobe = 0;
    always @(posedge clk) begin
        cyc++;
        if (n_valid && n_ready && !n_write && n_addr >= 32'hc0000000) t_acc = cyc;
        if (axim.m_arvalid && axim.m_arready) t_mar = cyc;
        if (d_arvalid && d_arready) t_dar = cyc;
        if (d_rvalid && d_rready) t_dr = cyc;
        if (axim.m_rvalid && axim.m_rready) t_sr = cyc;
        if (n_rsp_valid && n_rsp_ready && t_dr - t_dar == 1 && nprobe < 3) begin
            nprobe++;
            $display("P4_PROBE hit: accept->masterAR %0d, ->bridgeAR %0d, ->bridgeR %0d, ->fabricR %0d, ->response %0d, total %0d",
                     t_mar - t_acc, t_dar - t_mar, t_dr - t_dar, t_sr - t_dr, cyc - t_sr, cyc - t_acc);
        end
    end
    // BurstRead: request accept -> first and 8th native response of a line burst (first 3 after DDR ready)
    integer t_bacc = 0, t_bfirst = 0, nb = 0, nbprobe = 0;
    always @(posedge clk) if (mem_ready) begin
        if (n_valid && n_ready && n_burst) begin t_bacc = cyc; nb = 0; end
        if (n_rsp_valid && n_rsp_ready && t_bacc != 0) begin
            if (nb == 0) t_bfirst = cyc;
            nb++;
            if (n_rsp_last && nb == 8 && nbprobe < 3) begin
                nbprobe++;
                $display("P4_PROBE burst: accept->first %0d, first->last %0d, total %0d", t_bfirst - t_bacc, cyc - t_bfirst, cyc - t_bacc);
            end
            if (n_rsp_last) t_bacc = 0;
        end
    end
`endif endmodule
module tb_soc_axi_unit_linebuf; tb_soc_axi_unit #(.LineBuf(1)) u(); endmodule
module tb_soc_axi_unit_burst; tb_soc_axi_unit #(.Burst(1)) u(); endmodule
module tb_soc_axi_unit_burst_linebuf; tb_soc_axi_unit #(.LineBuf(1), .Burst(1)) u(); endmodule
