// AXI-B1 CPU subsystem boundary (ICD section 2): native D backend request -> AXI4 master.
// Strictly one transaction in flight; a store answers only after its B response, so access
// faults stay precise and the side effect happens once. LEN=0, SIZE=2, INCR; ID={src,owner}.
// src (Linux C1, docs/linux/I_DDR_INTERFACE.md section 9): 0 = D side, 1 = I side (cpu_mem_router); tie 0
// where only D uses the master. idle_o = no AXI transaction in flight and no response waiting.
// BurstRead (docs/linux/BURST_DESIGN.md 4.3.2; 0 = unchanged): a read accepted with n_burst_i is one INCR
// LEN=7 SIZE=2 read of the aligned line at n_addr_i. Its 8 beats leave as 8 native responses in order, each
// with its own error bit; n_last_o marks the 8th. R is taken only when the response register can be refilled
// (RREADY follows n_ready_i). An RLAST before the 8th beat errors that beat and the master pads the rest locally
// with error responses (no bus beats); a missing RLAST errors the 8th. Both stay fail-stop at system level
// (I_DDR_INTERFACE.md section 13): the RLAST check is a fatal assertion unless +axim_no_rlast_check is given.
module soc_cpu_axi_master #(parameter bit BurstRead = 0) (
    input wire clk_i, rst_i,
    input wire n_valid_i, output wire n_ready_o,
    input wire [31:0] n_addr_i, n_data_i, input wire n_write_i,
    input wire [3:0] n_mask_i, input wire [2:0] n_owner_i, input wire n_src_i, input wire n_burst_i,
    output wire n_valid_o, input wire n_ready_i,
    output wire [31:0] n_data_o, output wire n_error_o, output wire [2:0] n_owner_o,
    output wire n_src_o, output wire n_last_o, output wire idle_o,
    output wire [3:0] m_awid, output wire [31:0] m_awaddr, output wire [7:0] m_awlen,
    output wire [2:0] m_awsize, output wire [1:0] m_awburst, output wire m_awvalid, input wire m_awready,
    output wire [31:0] m_wdata, output wire [3:0] m_wstrb, output wire m_wlast,
    output wire m_wvalid, input wire m_wready,
    input wire [3:0] m_bid, input wire [1:0] m_bresp, input wire m_bvalid, output wire m_bready,
    output wire [3:0] m_arid, output wire [31:0] m_araddr, output wire [7:0] m_arlen,
    output wire [2:0] m_arsize, output wire [1:0] m_arburst, output wire m_arvalid, input wire m_arready,
    input wire [3:0] m_rid, input wire [31:0] m_rdata, input wire [1:0] m_rresp,
    input wire m_rlast, input wire m_rvalid, output wire m_rready
);
    logic busy_q, write_q, aw_q, w_q, ar_q, rsp_q, err_q, src_q;
    logic burst_q, pad_q, last_q;        // BurstRead only (constant 0 otherwise)
    logic [2:0] cnt_q;                   // index of the next burst response
    logic [31:0] addr_q, data_q, rdata_q;
    logic [3:0] mask_q;
    logic [2:0] owner_q;
    wire accept = n_valid_i && n_ready_o;
    wire room = !rsp_q || n_ready_i;     // the response register can take a new response this cycle
    assign n_ready_o = !rst_i && !busy_q && (!rsp_q || n_ready_i);
    assign n_valid_o = rsp_q && !rst_i;
    assign n_data_o = rdata_q;
    assign n_error_o = err_q;
    assign n_owner_o = owner_q;
    assign n_src_o = src_q;
    assign n_last_o = !BurstRead || last_q;
    assign idle_o = !busy_q && !rsp_q;
    assign m_awid = {src_q, owner_q};
    assign m_arid = {src_q, owner_q};
    assign m_awaddr = addr_q;
    assign m_araddr = addr_q;
    assign m_awlen = 8'd0;
    assign m_arlen = burst_q ? 8'd7 : 8'd0;
    assign m_awsize = 3'd2;
    assign m_arsize = 3'd2;
    assign m_awburst = 2'b01;
    assign m_arburst = 2'b01;
    assign m_awvalid = aw_q;
    assign m_wvalid = w_q;
    assign m_arvalid = ar_q;
    assign m_wdata = data_q;
    assign m_wstrb = mask_q;
    assign m_wlast = 1'b1;
    assign m_bready = busy_q && write_q && !aw_q && !w_q;
    assign m_rready = busy_q && !write_q && !ar_q && !pad_q && (!burst_q || room);
    wire b_done = m_bvalid && m_bready;
    wire r_done = m_rvalid && m_rready;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            busy_q <= 0; write_q <= 0; aw_q <= 0; w_q <= 0; ar_q <= 0;
            rsp_q <= 0; err_q <= 0; addr_q <= 0; data_q <= 0; rdata_q <= 0; mask_q <= 0; owner_q <= 0; src_q <= 0;
            burst_q <= 0; pad_q <= 0; last_q <= 0; cnt_q <= 0;
        end else begin
            if (n_valid_o && n_ready_i) rsp_q <= 0;
            if (accept) begin
                busy_q <= 1;
                write_q <= n_write_i;
                aw_q <= n_write_i;
                w_q <= n_write_i;
                ar_q <= !n_write_i;
                addr_q <= n_addr_i;
                data_q <= n_data_i;
                mask_q <= n_mask_i;
                owner_q <= n_owner_i;
                src_q <= n_src_i;
                burst_q <= BurstRead && !n_write_i && n_burst_i;
                pad_q <= 0;
                cnt_q <= 0;
            end
            if (m_awvalid && m_awready) aw_q <= 0;
            if (m_wvalid && m_wready) w_q <= 0;
            if (m_arvalid && m_arready) ar_q <= 0;
            if (b_done) begin
                busy_q <= 0; rsp_q <= 1; rdata_q <= 0; err_q <= m_bresp != 2'b00; last_q <= 1;
            end
            if (r_done) begin
                rsp_q <= 1; rdata_q <= m_rdata;
                if (!burst_q || cnt_q == 3'd7) begin
                    // single read, or the 8th burst beat (RLAST missing here = error)
                    busy_q <= 0; burst_q <= 0; err_q <= m_rresp != 2'b00 || !m_rlast; last_q <= 1;
                end else begin
                    // beats 1..7; an early RLAST errors this beat and ends the bus transaction
                    err_q <= m_rresp != 2'b00 || m_rlast; last_q <= 0; cnt_q <= cnt_q + 3'd1;
                    if (m_rlast) pad_q <= 1;
                end
            end
            if (pad_q && room) begin
                rsp_q <= 1; rdata_q <= 0; err_q <= 1; cnt_q <= cnt_q + 3'd1;
                if (cnt_q == 3'd7) begin busy_q <= 0; burst_q <= 0; pad_q <= 0; last_q <= 1; end
                else last_q <= 0;
            end
        end
    end
`ifndef SYNTHESIS
    bit rlast_check = !$test$plusargs("axim_no_rlast_check");   // no initial block: keeps the RNG thread order of B0 TBs
    always @(posedge clk_i) if (!rst_i) begin
        if (m_bvalid && !busy_q) $fatal(1, "AXIM_B_WITHOUT_WRITE");
        if (m_rvalid && !busy_q) $fatal(1, "AXIM_R_WITHOUT_READ");
        if (b_done && m_bid !== m_awid) $fatal(1, "AXIM_BID_MISMATCH");
        if (r_done && (m_rid !== m_arid || (rlast_check && m_rlast !== (!burst_q || cnt_q == 3'd7))))
            $fatal(1, "AXIM_RID_OR_RLAST");
        if (accept && n_burst_i && (!BurstRead || n_write_i)) $fatal(1, "AXIM_BURST_REQUEST");
        if (m_arvalid && !(m_arlen == 0 || (m_arlen == 7 && m_araddr[4:0] == 0))) $fatal(1, "AXIM_AR_SHAPE");
        if (pad_q && !(busy_q && burst_q && !ar_q)) $fatal(1, "AXIM_PAD_STATE");
        if (!BurstRead && (burst_q || pad_q)) $fatal(1, "AXIM_BURST_DISABLED_ACTIVE");
    end
`endif
endmodule
