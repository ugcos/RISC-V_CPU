// AXI-B1 gate-level wrapper (D4 G6 netlist check): every new SoC interconnect module in one synthesizable
// unit, wired exactly as in soc_cpu_domain/soc_top. Ports only, so tb_soc_axi_unit can drive the RTL
// or the PDS-synthesized netlist of this module unchanged.
module soc_axi_chain #(parameter logic [31:0] DdrBytes = 32'h02000000) (
    input wire clk, rst, core_clk, rst_n, mem_ready, done_pulse,
    output wire irq,
    // CPU native backend side
    input wire n_valid, output wire n_ready, input wire [31:0] n_addr, n_wdata, input wire n_write,
    input wire [3:0] n_mask, input wire [2:0] n_owner,
    output wire n_rsp_valid, input wire n_rsp_ready, output wire [31:0] n_rsp_data, output wire n_rsp_error,
    output wire [2:0] n_rsp_owner,
    // two native targets behind soc_axil_native (L0 bench-like, L1 npu-like), index t*W
    output wire [1:0] t_req, input wire [1:0] t_ready, output wire [63:0] t_addr, t_wdata, output wire [1:0] t_write,
    output wire [7:0] t_mask, output wire [5:0] t_owner,
    input wire [1:0] t_valid, output wire [1:0] t_rsp_ready, input wire [63:0] t_data, input wire [1:0] t_error,
    // S0 burst master (v5_wdma side)
    input wire [31:0] w0_awaddr, input wire [7:0] w0_awlen, input wire w0_awvalid, output wire w0_awready,
    input wire [255:0] w0_wdata, input wire [31:0] w0_wstrb, input wire w0_wlast, input wire w0_wvalid, output wire w0_wready,
    output wire w0_bvalid, output wire [1:0] w0_bresp,
    input wire [31:0] w0_araddr, input wire [7:0] w0_arlen, input wire w0_arvalid, output wire w0_arready,
    output wire w0_rvalid, output wire w0_rlast, output wire [1:0] w0_rresp, output wire [255:0] r_data,
    // HMIC master
    output wire [31:0] h_awaddr, output wire [7:0] h_awlen, output wire [2:0] h_awsize, output wire [1:0] h_awburst,
    output wire h_awvalid, input wire h_awready,
    output wire [255:0] h_wdata, output wire [31:0] h_wstrb, output wire h_wlast, output wire h_wvalid, input wire h_wready,
    input wire [1:0] h_bresp, input wire h_bvalid, output wire h_bready,
    output wire [31:0] h_araddr, output wire [7:0] h_arlen, output wire [2:0] h_arsize, output wire [1:0] h_arburst,
    output wire h_arvalid, input wire h_arready,
    input wire [255:0] h_rdata, input wire [1:0] h_rresp, input wire h_rlast, input wire h_rvalid, output wire h_rready,
    output wire [7:0] h_awid, h_arid
);
    wire [3:0] c_awid, c_bid, c_arid, c_rid; wire [31:0] c_awaddr, c_wdata, c_araddr, c_rdata;
    wire [7:0] c_awlen, c_arlen; wire [2:0] c_awsize, c_arsize; wire [1:0] c_awburst, c_arburst, c_bresp, c_rresp;
    wire [3:0] c_wstrb;
    wire c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready, c_arvalid, c_arready, c_rlast, c_rvalid, c_rready;
    soc_cpu_axi_master axim(.clk_i(clk), .rst_i(rst),
        .n_valid_i(n_valid), .n_ready_o(n_ready), .n_addr_i(n_addr), .n_data_i(n_wdata), .n_write_i(n_write),
        .n_mask_i(n_mask), .n_owner_i(n_owner), .n_src_i(1'b0), .n_burst_i(1'b0), .n_src_o(), .n_last_o(), .idle_o(), .n_valid_o(n_rsp_valid), .n_ready_i(n_rsp_ready),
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
    soc_axi_fabric fab(.clk_i(clk), .rst_i(rst),
        .s_awid(c_awid), .s_awaddr(c_awaddr), .s_awlen(c_awlen), .s_awsize(c_awsize), .s_awburst(c_awburst),
        .s_awvalid(c_awvalid), .s_awready(c_awready), .s_wdata(c_wdata), .s_wstrb(c_wstrb), .s_wlast(c_wlast),
        .s_wvalid(c_wvalid), .s_wready(c_wready), .s_bid(c_bid), .s_bresp(c_bresp), .s_bvalid(c_bvalid), .s_bready(c_bready),
        .s_arid(c_arid), .s_araddr(c_araddr), .s_arlen(c_arlen), .s_arsize(c_arsize), .s_arburst(c_arburst),
        .s_arvalid(c_arvalid), .s_arready(c_arready), .s_rid(c_rid), .s_rdata(c_rdata), .s_rresp(c_rresp),
        .s_rlast(c_rlast), .s_rvalid(c_rvalid), .s_rready(c_rready),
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
    for (genvar t = 0; t < 2; t++) begin : gen_native
        soc_axil_native shim(.clk_i(clk), .rst_i(rst),
            .s_awaddr(l_awaddr[t*32 +: 32]), .s_awvalid(l_awvalid[t]), .s_awready(l_awready[t]),
            .s_wdata(l_wdata[t*32 +: 32]), .s_wstrb(l_wstrb[t*4 +: 4]), .s_wvalid(l_wvalid[t]), .s_wready(l_wready[t]),
            .s_bresp(l_bresp[t*2 +: 2]), .s_bvalid(l_bvalid[t]), .s_bready(l_bready[t]),
            .s_araddr(l_araddr[t*32 +: 32]), .s_arvalid(l_arvalid[t]), .s_arready(l_arready[t]),
            .s_rdata(l_rdata[t*32 +: 32]), .s_rresp(l_rresp[t*2 +: 2]), .s_rvalid(l_rvalid[t]), .s_rready(l_rready[t]),
            .n_valid_o(t_req[t]), .n_ready_i(t_ready[t]), .n_addr_o(t_addr[t*32 +: 32]), .n_data_o(t_wdata[t*32 +: 32]),
            .n_write_o(t_write[t]), .n_mask_o(t_mask[t*4 +: 4]), .n_owner_o(t_owner[t*3 +: 3]),
            .n_valid_i(t_valid[t]), .n_ready_o(t_rsp_ready[t]), .n_data_i(t_data[t*32 +: 32]), .n_error_i(t_error[t]));
    end
    soc_ctrl #(.DdrBytes(DdrBytes)) ctrl(.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[95:64]), .s_awvalid(l_awvalid[2]), .s_awready(l_awready[2]),
        .s_wdata(l_wdata[95:64]), .s_wstrb(l_wstrb[11:8]), .s_wvalid(l_wvalid[2]), .s_wready(l_wready[2]),
        .s_bresp(l_bresp[5:4]), .s_bvalid(l_bvalid[2]), .s_bready(l_bready[2]),
        .s_araddr(l_araddr[95:64]), .s_arvalid(l_arvalid[2]), .s_arready(l_arready[2]),
        .s_rdata(l_rdata[95:64]), .s_rresp(l_rresp[5:4]), .s_rvalid(l_rvalid[2]), .s_rready(l_rready[2]),
        .npu_done_i(done_pulse), .ddr_ready_i(1'b1), .irq_o(irq));
    wire [31:0] b_awaddr, b_araddr; wire [7:0] b_awlen, b_arlen; wire [2:0] b_awsize, b_arsize;
    wire [1:0] b_awburst, b_arburst, b_bresp, b_rresp; wire [255:0] b_wdata; wire [31:0] b_wstrb;
    wire b_awvalid, b_awready, b_wlast, b_wvalid, b_wready, b_bvalid, b_bready, b_arvalid, b_arready, b_rlast, b_rvalid, b_rready;
    wire [1:0] a_rresp, a_bresp, a_rvalid, a_bvalid; wire a_rlast;
    soc_ddr_bridge #(.DdrBytes(DdrBytes)) ddrb(.clk_c(clk), .rst_c(rst),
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
        .m_arready(b_arready), .m_rdata(r_data), .m_rresp(b_rresp), .m_rlast(b_rlast), .m_rvalid(b_rvalid), .m_rready(b_rready));
    soc_ddr_arbiter arb(.clk(core_clk), .rst_n(rst_n),
        .s_awaddr({b_awaddr, w0_awaddr}), .s_awlen({b_awlen, w0_awlen}), .s_awsize({b_awsize, 3'd5}),
        .s_awburst({b_awburst, 2'b01}), .s_awvalid({b_awvalid, w0_awvalid}), .s_awready({b_awready, w0_awready}),
        .s_wdata({b_wdata, w0_wdata}), .s_wstrb({b_wstrb, w0_wstrb}), .s_wlast({b_wlast, w0_wlast}),
        .s_wvalid({b_wvalid, w0_wvalid}), .s_wready({b_wready, w0_wready}),
        .s_bresp(a_bresp), .s_bvalid(a_bvalid), .s_bready({b_bready, 1'b1}),
        .s_araddr({b_araddr, w0_araddr}), .s_arlen({b_arlen, w0_arlen}), .s_arsize({b_arsize, 3'd5}),
        .s_arburst({b_arburst, 2'b01}), .s_arvalid({b_arvalid, w0_arvalid}), .s_arready({b_arready, w0_arready}),
        .s_rdata(r_data), .s_rresp(a_rresp), .s_rlast(a_rlast), .s_rvalid(a_rvalid), .s_rready({b_rready, 1'b1}),
        .m_awaddr(h_awaddr), .m_awlen(h_awlen), .m_awsize(h_awsize), .m_awburst(h_awburst), .m_awvalid(h_awvalid),
        .m_awready(h_awready), .m_wdata(h_wdata), .m_wstrb(h_wstrb), .m_wlast(h_wlast), .m_wvalid(h_wvalid),
        .m_wready(h_wready), .m_bresp(h_bresp), .m_bvalid(h_bvalid), .m_bready(h_bready),
        .m_araddr(h_araddr), .m_arlen(h_arlen), .m_arsize(h_arsize), .m_arburst(h_arburst), .m_arvalid(h_arvalid),
        .m_arready(h_arready), .m_rdata(h_rdata), .m_rresp(h_rresp), .m_rlast(h_rlast), .m_rvalid(h_rvalid),
        .m_rready(h_rready), .m_awid(h_awid), .m_arid(h_arid));
    assign b_rresp = a_rresp, b_rlast = a_rlast, b_rvalid = a_rvalid[1];
    assign b_bresp = a_bresp, b_bvalid = a_bvalid[1];
    assign w0_rvalid = a_rvalid[0], w0_rlast = a_rlast, w0_rresp = a_rresp, w0_bvalid = a_bvalid[0], w0_bresp = a_bresp;
endmodule
