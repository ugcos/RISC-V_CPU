// AXI-B1 two-master DDR arbiter (ICD section 8), core clock. S0 = v5_wdma, S1 = soc_ddr_bridge.
// Every transaction leaves with ID 0, so HMIC returns R bursts and B responses in address-handshake
// order (AXI same-ID ordering); grant order FIFOs route them back. W follows the AW grant order.
// RREADY/BREADY toward HMIC are the owner's (both owners hold them at 1; checked in simulation).
module soc_ddr_arbiter #(parameter integer Depth = 8) (
    input wire clk, rst_n,
    input wire [2*32-1:0] s_awaddr, input wire [2*8-1:0] s_awlen, input wire [2*3-1:0] s_awsize,
    input wire [2*2-1:0] s_awburst, input wire [1:0] s_awvalid, output wire [1:0] s_awready,
    input wire [2*256-1:0] s_wdata, input wire [2*32-1:0] s_wstrb, input wire [1:0] s_wlast,
    input wire [1:0] s_wvalid, output wire [1:0] s_wready,
    output wire [1:0] s_bresp, output wire [1:0] s_bvalid, input wire [1:0] s_bready,
    input wire [2*32-1:0] s_araddr, input wire [2*8-1:0] s_arlen, input wire [2*3-1:0] s_arsize,
    input wire [2*2-1:0] s_arburst, input wire [1:0] s_arvalid, output wire [1:0] s_arready,
    output wire [255:0] s_rdata, output wire [1:0] s_rresp, output wire s_rlast,
    output wire [1:0] s_rvalid, input wire [1:0] s_rready,
    output wire [31:0] m_awaddr, output wire [7:0] m_awlen, output wire [2:0] m_awsize,
    output wire [1:0] m_awburst, output wire m_awvalid, input wire m_awready,
    output wire [255:0] m_wdata, output wire [31:0] m_wstrb, output wire m_wlast,
    output wire m_wvalid, input wire m_wready,
    input wire [1:0] m_bresp, input wire m_bvalid, output wire m_bready,
    output wire [31:0] m_araddr, output wire [7:0] m_arlen, output wire [2:0] m_arsize,
    output wire [1:0] m_arburst, output wire m_arvalid, input wire m_arready,
    input wire [255:0] m_rdata, input wire [1:0] m_rresp, input wire m_rlast,
    input wire m_rvalid, output wire m_rready,
    output wire [7:0] m_awid, output wire [7:0] m_arid
);
    localparam integer PW = $clog2(Depth);
    // grant-order queues: one bit per entry = owning slave
    logic [Depth-1:0] rq_q, wq_q, bq_q;
    logic [PW-1:0] rq_rd, rq_wr, wq_rd, wq_wr, bq_rd, bq_wr;
    logic [PW:0] rq_n, wq_n, bq_n;
    wire rq_full = rq_n == Depth, wq_full = wq_n == Depth, bq_full = bq_n == Depth;
    wire rq_empty = rq_n == 0, wq_empty = wq_n == 0, bq_empty = bq_n == 0;
    wire rh = rq_q[rq_rd], wh = wq_q[wq_rd], bh = bq_q[bq_rd];
    // address grants: locked from selection to handshake
    logic ar_lock, ar_sel, ar_last, aw_lock, aw_sel, aw_last;
    wire ar_pick = s_arvalid[1] && (!s_arvalid[0] || !ar_last);
    wire aw_pick = s_awvalid[1] && (!s_awvalid[0] || !aw_last);
    assign m_arvalid = ar_lock;
    assign m_araddr = s_araddr[ar_sel*32 +: 32];
    assign m_arlen = s_arlen[ar_sel*8 +: 8];
    assign m_arsize = s_arsize[ar_sel*3 +: 3];
    assign m_arburst = s_arburst[ar_sel*2 +: 2];
    assign s_arready = {ar_lock && ar_sel && m_arready, ar_lock && !ar_sel && m_arready};
    assign m_awvalid = aw_lock;
    assign m_awaddr = s_awaddr[aw_sel*32 +: 32];
    assign m_awlen = s_awlen[aw_sel*8 +: 8];
    assign m_awsize = s_awsize[aw_sel*3 +: 3];
    assign m_awburst = s_awburst[aw_sel*2 +: 2];
    assign s_awready = {aw_lock && aw_sel && m_awready, aw_lock && !aw_sel && m_awready};
    assign m_arid = 8'd0;
    assign m_awid = 8'd0;
    // W follows the AW grant order
    assign m_wvalid = !wq_empty && s_wvalid[wh];
    assign m_wdata = s_wdata[wh*256 +: 256];
    assign m_wstrb = s_wstrb[wh*32 +: 32];
    assign m_wlast = s_wlast[wh];
    assign s_wready = {!wq_empty && wh && m_wready, !wq_empty && !wh && m_wready};
    // R and B to the queue head owner; data broadcast
    assign s_rdata = m_rdata;
    assign s_rresp = m_rresp;
    assign s_rlast = m_rlast;
    assign s_rvalid = {m_rvalid && !rq_empty && rh, m_rvalid && !rq_empty && !rh};
    assign m_rready = rq_empty ? 1'b1 : s_rready[rh];
    assign s_bresp = m_bresp;
    assign s_bvalid = {m_bvalid && !bq_empty && bh, m_bvalid && !bq_empty && !bh};
    assign m_bready = bq_empty ? 1'b1 : s_bready[bh];
    wire ar_hs = m_arvalid && m_arready, aw_hs = m_awvalid && m_awready;
    wire r_pop = m_rvalid && m_rready && m_rlast && !rq_empty;
    wire w_pop = m_wvalid && m_wready && m_wlast;
    wire b_pop = m_bvalid && m_bready && !bq_empty;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rq_q <= 0; wq_q <= 0; bq_q <= 0;
            rq_rd <= 0; rq_wr <= 0; wq_rd <= 0; wq_wr <= 0; bq_rd <= 0; bq_wr <= 0;
            rq_n <= 0; wq_n <= 0; bq_n <= 0;
            ar_lock <= 0; ar_sel <= 0; ar_last <= 0; aw_lock <= 0; aw_sel <= 0; aw_last <= 0;
        end else begin
            if (!ar_lock) begin
                if (|s_arvalid && !rq_full) begin ar_lock <= 1; ar_sel <= ar_pick; end
            end else if (ar_hs) begin
                ar_lock <= 0; ar_last <= ar_sel; rq_q[rq_wr] <= ar_sel; rq_wr <= rq_wr + 1'b1;
            end
            if (!aw_lock) begin
                if (|s_awvalid && !wq_full && !bq_full) begin aw_lock <= 1; aw_sel <= aw_pick; end
            end else if (aw_hs) begin
                aw_lock <= 0; aw_last <= aw_sel;
                wq_q[wq_wr] <= aw_sel; wq_wr <= wq_wr + 1'b1;
                bq_q[bq_wr] <= aw_sel; bq_wr <= bq_wr + 1'b1;
            end
            if (r_pop) rq_rd <= rq_rd + 1'b1;
            if (w_pop) wq_rd <= wq_rd + 1'b1;
            if (b_pop) bq_rd <= bq_rd + 1'b1;
            rq_n <= rq_n + (ar_hs ? 1'b1 : 1'b0) - (r_pop ? 1'b1 : 1'b0);
            wq_n <= wq_n + (aw_hs ? 1'b1 : 1'b0) - (w_pop ? 1'b1 : 1'b0);
            bq_n <= bq_n + (aw_hs ? 1'b1 : 1'b0) - (b_pop ? 1'b1 : 1'b0);
        end
    end
`ifndef SYNTHESIS
    always @(posedge clk) if (rst_n) begin
        if (m_rvalid && rq_empty) $fatal(1, "ARB_R_WITHOUT_AR");
        if (m_bvalid && bq_empty) $fatal(1, "ARB_B_WITHOUT_AW");
        if (m_rvalid && !m_rready) $fatal(1, "ARB_HMIC_RREADY_LOW");
        if (m_bvalid && !m_bready) $fatal(1, "ARB_HMIC_BREADY_LOW");
    end
`endif
endmodule
