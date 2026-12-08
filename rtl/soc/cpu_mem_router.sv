// Linux C1 (docs/linux/I_DDR_INTERFACE.md revision 2, sections 2, 6, 8, 9): one AXI master shared by
// the I-cache backend and the AXI-bound D requests of cpu_subsys.
//   I: local RAM window -> passed through to the native RAM I port (unchanged timing);
//      DDR exec window (DdrExecEnable) -> i2axi: one 64-bit read becomes two 32-bit native reads of
//      soc_cpu_axi_master (A, then A+4), each with its own error bit (RRESP!=OKAY || !RLAST of that read);
//      anything else -> local error response {1,1}.
//   D: soc_cpu_axi_master native port, unchanged protocol; passes straight through when I is idle.
// One I transaction at a time; an accepted I request is never cancelled (fetch discards flushed data).
// The I side holds the grant from its first native read until its 64-bit response is consumed; when
// I and D both wait, the side not granted last wins. idle_o = router_idle (section 6.2).
// BurstRead (docs/linux/BURST_DESIGN.md 4.3.5; 0 = unchanged): an I request with ui_burst_i (I-cache line fill in the
// DDR window, line-aligned address) is one LEN=7 read; its 8 beats become 4 64-bit responses ({odd, even} beat,
// one error bit per word) and I holds the grant until the 4th is consumed. A D request with d_burst_i is passed to
// the master as a line burst; D holds the grant until the response marked last is consumed.
module cpu_mem_router #(
    parameter bit DdrExecEnable = 0,
    parameter bit BurstRead = 0,
    parameter logic [31:0] RamBase = 32'h80000000, RamLimit = 32'h80008000,
    parameter logic [31:0] IExecBase = 32'hC0000000, IExecLimit = 32'hD0000000
) (
    input wire clk_i, rst_i,
    // I-cache backend (pipelined_icache mem_* / cache_frontend mi_*)
    input wire ui_valid_i, output wire ui_ready_o, input wire [31:0] ui_addr_i, input wire ui_id_i, input wire ui_burst_i,
    output wire ui_valid_o, input wire ui_ready_i, output wire [63:0] ui_data_o,
    output wire [1:0] ui_error_o, output wire ui_id_o,
    // native local RAM I port
    output wire ri_valid_o, input wire ri_ready_i, output wire [31:0] ri_addr_o, output wire ri_id_o,
    input wire ri_valid_i, output wire ri_ready_o, input wire [63:0] ri_data_i,
    input wire [1:0] ri_error_i, input wire ri_id_i,
    // AXI-bound D requests (soc_cpu_axi_master native protocol)
    input wire d_valid_i, output wire d_ready_o,
    input wire [31:0] d_addr_i, d_data_i, input wire d_write_i,
    input wire [3:0] d_mask_i, input wire [2:0] d_owner_i, input wire d_burst_i,
    output wire d_valid_o, input wire d_ready_i,
    output wire [31:0] d_data_o, output wire d_error_o, output wire [2:0] d_owner_o,
    output wire idle_o,
    // AXI4 master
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
    typedef enum logic [3:0] {IIdle, IRd0, IW0, IRd1, IW1, IRsp, IRdB, IWB0, IWB1, IRspB} istate_t;
    typedef enum logic [1:0] {GrantNone, GrantI, GrantD} grant_t;
    istate_t i_state;
    grant_t grant_q;
    logic last_i_q;                      // last native grant went to I
    logic i_out_q;                       // a RAM / local-error I request is outstanding
    logic i_err_rsp_q, i_rsp_valid_q;
    logic [31:0] i_addr_q, word0_q, word1_q;
    logic i_id_q, err0_q, err1_q;
    logic [1:0] pair_q;                  // BurstRead: index of the 64-bit response being assembled
    // ---- I request routing ----
    wire to_ram = ui_addr_i >= RamBase && ({1'b0, ui_addr_i} + 33'd8) <= {1'b0, RamLimit};
    wire to_ddr = DdrExecEnable && ui_addr_i >= IExecBase && ({1'b0, ui_addr_i} + 33'd8) <= {1'b0, IExecLimit};
    wire i_free = !i_out_q && i_state == IIdle;
    assign ri_valid_o = ui_valid_i && to_ram && i_free;
    assign ri_addr_o = ui_addr_i;
    assign ri_id_o = ui_id_i;
    assign ui_ready_o = !rst_i && i_free && (to_ram ? ri_ready_i : 1'b1);
    wire ui_fire = ui_valid_i && ui_ready_o;
    // ---- native master and arbitration ----
    wire a_ready, a_valid, a_error, a_src, a_idle, a_last;
    wire [31:0] a_data;
    wire [2:0] a_owner;
    wire i_req = i_state == IRd0 || i_state == IRd1 || i_state == IRdB;
    // Section 2.3: grant only when the master can accept; on a tie the side not granted last wins.
    // I holds the grant between its two reads (IRd1 implies GrantI), so D can only win in IRd0.
    wire d_blocked = grant_q == GrantI || (i_req && !last_i_q);
    wire i_pick = i_req && (grant_q == GrantI || !d_valid_i || !last_i_q);
    wire d_pick = d_valid_i && !d_blocked;
    wire n_src = i_pick;
    wire n_valid = i_pick || d_pick;
    wire n_fire = n_valid && a_ready;
    assign d_ready_o = !rst_i && !d_blocked && a_ready;
    // responses go to the source latched in the master (A-ROUTE)
    wire i_take = a_valid && a_src && (i_state == IW0 || i_state == IW1 || i_state == IWB0 || i_state == IWB1);
    assign d_valid_o = a_valid && !a_src;
    assign d_data_o = a_data;
    assign d_error_o = a_error;
    assign d_owner_o = a_owner;
    soc_cpu_axi_master #(.BurstRead(BurstRead)) u_axim (
        .clk_i(clk_i), .rst_i(rst_i),
        .n_valid_i(n_valid && !rst_i), .n_ready_o(a_ready),
        .n_addr_i(n_src ? (i_state == IRd1 ? i_addr_q + 32'd4 : i_addr_q) : d_addr_i),
        .n_data_i(n_src ? 32'd0 : d_data_i), .n_write_i(n_src ? 1'b0 : d_write_i),
        .n_mask_i(n_src ? 4'hf : d_mask_i), .n_owner_i(n_src ? {2'b00, i_id_q} : d_owner_i), .n_src_i(n_src),
        .n_burst_i(n_src ? i_state == IRdB : d_burst_i),
        .n_valid_o(a_valid), .n_ready_i(a_src ? i_take : d_ready_i),
        .n_data_o(a_data), .n_error_o(a_error), .n_owner_o(a_owner), .n_src_o(a_src), .n_last_o(a_last), .idle_o(a_idle),
        .m_awid(m_awid), .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awsize(m_awsize), .m_awburst(m_awburst),
        .m_awvalid(m_awvalid), .m_awready(m_awready),
        .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
        .m_bid(m_bid), .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready),
        .m_arid(m_arid), .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arsize(m_arsize), .m_arburst(m_arburst),
        .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rid(m_rid), .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast), .m_rvalid(m_rvalid), .m_rready(m_rready));
    // ---- I response ----
    assign ui_valid_o = !rst_i && (ri_valid_i || i_rsp_valid_q || i_err_rsp_q);
    assign ui_data_o = ri_valid_i ? ri_data_i : i_rsp_valid_q ? {word1_q, word0_q} : 64'd0;
    assign ui_error_o = ri_valid_i ? ri_error_i : i_rsp_valid_q ? {err1_q, err0_q} : 2'b11;
    assign ui_id_o = ri_valid_i ? ri_id_i : i_id_q;
    assign ri_ready_o = ui_ready_i;
    wire ui_rsp_fire = ui_valid_o && ui_ready_i;
    wire d_rsp_fire = d_valid_o && d_ready_i;
    assign idle_o = i_state == IIdle && !i_rsp_valid_q && grant_q == GrantNone && a_idle;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            i_state <= IIdle; grant_q <= GrantNone; last_i_q <= 0; i_out_q <= 0;
            i_err_rsp_q <= 0; i_rsp_valid_q <= 0;
            i_addr_q <= 0; word0_q <= 0; word1_q <= 0; i_id_q <= 0; err0_q <= 0; err1_q <= 0; pair_q <= 0;
        end else begin
            if (n_fire) last_i_q <= n_src;
            if (n_fire && !n_src) grant_q <= GrantD;
            if (d_rsp_fire && a_last && grant_q == GrantD && !(n_fire && !n_src)) grant_q <= GrantNone;
            if (ui_fire && !to_ddr) begin
                i_out_q <= 1;
                i_id_q <= ui_id_i;
                i_err_rsp_q <= !to_ram;
            end
            if (ui_rsp_fire && i_out_q) begin
                i_out_q <= 0;
                i_err_rsp_q <= 0;
            end
            case (i_state)
                IIdle: if (ui_fire && to_ddr) begin
                    i_addr_q <= ui_addr_i; i_id_q <= ui_id_i; pair_q <= 0;
                    i_state <= BurstRead && ui_burst_i ? IRdB : IRd0;
                end
                IRd0: if (n_fire && n_src) begin grant_q <= GrantI; i_state <= IW0; end
                IW0: if (i_take) begin
                    word0_q <= a_error ? 32'd0 : a_data; err0_q <= a_error; i_state <= IRd1;
                end
                IRd1: if (n_fire && n_src) i_state <= IW1;
                IW1: if (i_take) begin
                    word1_q <= a_error ? 32'd0 : a_data; err1_q <= a_error;
                    i_rsp_valid_q <= 1; i_state <= IRsp;
                end
                IRsp: if (ui_rsp_fire) begin
                    i_rsp_valid_q <= 0; grant_q <= GrantNone; i_state <= IIdle;
                end
                // BurstRead (J1-J5): one line read, 4 x {beat 2p+1, beat 2p}
                IRdB: if (n_fire && n_src) begin grant_q <= GrantI; i_state <= IWB0; end
                IWB0: if (i_take) begin
                    word0_q <= a_error ? 32'd0 : a_data; err0_q <= a_error; i_state <= IWB1;
                end
                IWB1: if (i_take) begin
                    word1_q <= a_error ? 32'd0 : a_data; err1_q <= a_error;
                    i_rsp_valid_q <= 1; i_state <= IRspB;
                end
                IRspB: if (ui_rsp_fire) begin
                    i_rsp_valid_q <= 0;
                    if (pair_q == 2'd3) begin grant_q <= GrantNone; i_state <= IIdle; end
                    else begin pair_q <= pair_q + 2'd1; i_state <= IWB0; end
                end
                default: i_state <= IIdle;
            endcase
        end
    end
`ifndef SYNTHESIS
    logic [1:0] ui_out_q;                // independent outstanding count for A-ONE (I side)
    // a burst request is answered by 4 responses: only the 4th ends it
    wire ui_rsp_end = ui_rsp_fire && !(i_state == IRspB && pair_q != 2'd3);
    always_ff @(posedge clk_i) if (rst_i) ui_out_q <= 0;
        else ui_out_q <= ui_out_q + (ui_fire ? 2'd1 : 2'd0) - (ui_rsp_end ? 2'd1 : 2'd0);
    always @(posedge clk_i) if (!rst_i) begin
        if (ui_valid_i && ui_addr_i[2:0] != 0) $fatal(1, "ROUTER_I_UNALIGNED");
        if (ui_fire && ui_out_q != 0) $fatal(1, "ROUTER_A_ONE_I");
        if (ui_out_q > 1) $fatal(1, "ROUTER_A_ONE_I_COUNT");
        if ((ri_valid_i + i_rsp_valid_q + i_err_rsp_q) > 1) $fatal(1, "ROUTER_I_TWO_RESPONSES");
        if (ri_valid_i && !(i_out_q && !i_err_rsp_q)) $fatal(1, "ROUTER_RAM_RSP_UNEXPECTED");
        // BurstRead: the master may hold the next beat while the 64-bit response waits in IRspB
        if (a_valid && a_src && !(i_state == IW0 || i_state == IW1 || i_state == IWB0 || i_state == IWB1 || i_state == IRspB))
            $fatal(1, "ROUTER_A_ROUTE_I");
        if (a_valid && !a_src && grant_q != GrantD) $fatal(1, "ROUTER_A_ROUTE_D");
        if (n_fire && n_src && i_addr_q[2:0] != 0) $fatal(1, "ROUTER_A_PAIR_ALIGN");
        if (i_rsp_valid_q && i_state != IRsp && i_state != IRspB) $fatal(1, "ROUTER_A_PAIR_EARLY");
        if (n_fire && n_src && i_state == IRdB && i_addr_q[4:0] != 0) $fatal(1, "ROUTER_BURST_ALIGN");
        if (ui_fire && ui_burst_i && !(BurstRead && to_ddr)) $fatal(1, "ROUTER_BURST_NOT_DDR");
        if (n_fire && !n_src && d_burst_i && (!BurstRead || d_write_i || d_addr_i[4:0] != 0)) $fatal(1, "ROUTER_D_BURST_SHAPE");
        if (i_take && i_state == IWB1 && pair_q == 2'd3 && !a_last) $fatal(1, "ROUTER_BURST_LAST_MISSING");
        if (i_take && a_last && !(i_state == IWB1 && pair_q == 2'd3) && !(i_state == IW0 || i_state == IW1))
            $fatal(1, "ROUTER_BURST_LAST_EARLY");
        if (!DdrExecEnable && (i_state != IIdle || (n_fire && n_src))) $fatal(1, "ROUTER_A_OFF");
        if (idle_o && (m_awvalid || m_wvalid || m_arvalid || m_bvalid || m_rvalid)) $fatal(1, "ROUTER_A_IDLE");
        if (grant_q == GrantI && n_fire && !n_src) $fatal(1, "ROUTER_D_DURING_I_GRANT");
    end
`endif
endmodule
