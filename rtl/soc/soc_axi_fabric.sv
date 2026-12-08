// AXI-B1 fabric (ICD section 3): one AXI4 slave port (single CPU master, one transaction at a time)
// -> three AXI4-Lite masters (L0 bench_io, L1 NPU control, L2 soc_ctrl) and one AXI4 master (DDR).
// Decode at AR/AW acceptance; the target stays locked until the upstream response handshake.
// Unmapped addresses answer DECERR locally; LEN!=0 answers SLVERR locally (W beats are drained).
// LinuxMap (Linux D1, docs/linux/I_DDR_INTERFACE.md section 5): L0 = CLINT 0x4001_0000-0x4001_BFFF,
// L1 = UART 0x4000_2000-0x4000_2FFF, L2 = soc_ctrl, DDR unchanged; 0x8000_7FE0 and the NPU window are unmapped.
// BurstRead (docs/linux/BURST_DESIGN.md 4.2, 4.3.3; 0 = unchanged): reads of any LEN to the DDR target are forwarded
// with their LEN/SIZE/BURST (the bridge judges the shape) and each beat takes RWait -> RResp (2 cycles); RLAST is
// passed through and the transaction ends at RLAST or at the LEN+1st beat, whichever comes first. Unmapped reads
// (DECERR) and Lite reads with LEN!=0 (SLVERR) are answered locally with LEN+1 beats, RLAST on the last.
module soc_axi_fabric #(parameter integer IdW = 4, parameter bit LinuxMap = 0, parameter bit BurstRead = 0,
    parameter bit NpuWin = 0) (
    input wire clk_i, rst_i,
    // upstream AXI4 slave
    input wire [IdW-1:0] s_awid, input wire [31:0] s_awaddr, input wire [7:0] s_awlen,
    input wire [2:0] s_awsize, input wire [1:0] s_awburst, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wlast, input wire s_wvalid, output wire s_wready,
    output wire [IdW-1:0] s_bid, output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [IdW-1:0] s_arid, input wire [31:0] s_araddr, input wire [7:0] s_arlen,
    input wire [2:0] s_arsize, input wire [1:0] s_arburst, input wire s_arvalid, output wire s_arready,
    output wire [IdW-1:0] s_rid, output wire [31:0] s_rdata, output wire [1:0] s_rresp,
    output wire s_rlast, output wire s_rvalid, input wire s_rready,
    // AXI4-Lite masters, index k = 0 bench, 1 npu, 2 ctrl (flattened k*W)
    output wire [3*32-1:0] l_awaddr, output wire [2:0] l_awvalid, input wire [2:0] l_awready,
    output wire [3*32-1:0] l_wdata, output wire [3*4-1:0] l_wstrb, output wire [2:0] l_wvalid, input wire [2:0] l_wready,
    input wire [3*2-1:0] l_bresp, input wire [2:0] l_bvalid, output wire [2:0] l_bready,
    output wire [3*32-1:0] l_araddr, output wire [2:0] l_arvalid, input wire [2:0] l_arready,
    input wire [3*32-1:0] l_rdata, input wire [3*2-1:0] l_rresp, input wire [2:0] l_rvalid, output wire [2:0] l_rready,
    // AXI4 master to the DDR bridge
    output wire [IdW-1:0] d_awid, output wire [31:0] d_awaddr, output wire [7:0] d_awlen,
    output wire [2:0] d_awsize, output wire [1:0] d_awburst, output wire d_awvalid, input wire d_awready,
    output wire [31:0] d_wdata, output wire [3:0] d_wstrb, output wire d_wlast, output wire d_wvalid, input wire d_wready,
    input wire [IdW-1:0] d_bid, input wire [1:0] d_bresp, input wire d_bvalid, output wire d_bready,
    output wire [IdW-1:0] d_arid, output wire [31:0] d_araddr, output wire [7:0] d_arlen,
    output wire [2:0] d_arsize, output wire [1:0] d_arburst, output wire d_arvalid, input wire d_arready,
    input wire [IdW-1:0] d_rid, input wire [31:0] d_rdata, input wire [1:0] d_rresp,
    input wire d_rlast, input wire d_rvalid, output wire d_rready
);
    localparam logic [2:0] TNone = 0, TBench = 1, TNpu = 2, TCtrl = 3, TDdr = 4;
    typedef enum logic [2:0] {Idle, RAddr, RWait, RResp, WData, WAddr, WWait, WResp} state_t;
    state_t state_q;
    logic [2:0] tgt_q;
    logic [IdW-1:0] id_q;
    logic [31:0] addr_q, wdata_q, rdata_q;
    logic [3:0] wstrb_q;
    logic [2:0] size_q;
    logic [1:0] resp_q;
    logic bad_len_q, aw_pend_q, w_pend_q, first_w_q;
    logic [7:0] len_q, fcnt_q;          // BurstRead: read LEN and beats already passed upstream
    logic [1:0] arburst_q;
    logic rlast_q;                      // BurstRead: RLAST of the held downstream beat

    function automatic logic [2:0] decode(input logic [31:0] a);
        if (LinuxMap) begin
            if (a >= 32'h40010000 && a < 32'h4001c000) return TBench;
            if (a[31:12] == (32'h40002000 >> 12)) return TNpu;
            // NpuWin (Linux+NPU SoC): the NPU window shares Lite port 1 with the UART; split on address bit 17
            if (NpuWin && a[31:16] == 16'h4002) return TNpu;
            if (a[31:8] == (32'h4000b000 >> 8)) return TCtrl;
            if (a[31:30] == 2'b11) return TDdr;
            return TNone;
        end
        if (a[31:2] == (32'h80007fe0 >> 2)) return TBench;
        if (a[31:13] == (32'h40000000 >> 13)) return TBench;
        if (a >= 32'h40002000 && a < 32'h4000b000) return TNpu;
        if (a[31:8] == (32'h4000b000 >> 8)) return TCtrl;
        if (a[31:30] == 2'b11) return TDdr;
        return TNone;
    endfunction

    wire local_resp = tgt_q == TNone || bad_len_q;
    wire [1:0] local_code = tgt_q == TNone ? 2'b11 : 2'b10;
    wire lite = tgt_q == TBench || tgt_q == TNpu || tgt_q == TCtrl;
    wire [1:0] k = tgt_q == TNpu ? 2'd1 : (tgt_q == TCtrl ? 2'd2 : 2'd0);

    assign s_arready = !rst_i && state_q == Idle;
    assign s_awready = !rst_i && state_q == Idle && !s_arvalid;
    assign s_wready = !rst_i && state_q == WData;
    assign s_rvalid = !rst_i && state_q == RResp;
    assign s_rid = id_q;
    assign s_rdata = rdata_q;
    assign s_rresp = resp_q;
    assign s_rlast = !BurstRead || (local_resp ? fcnt_q == len_q : rlast_q);
    assign s_bvalid = !rst_i && state_q == WResp;
    assign s_bid = id_q;
    assign s_bresp = resp_q;

    wire dn_ar = state_q == RAddr;
    wire dn_aw = state_q == WAddr && aw_pend_q;
    wire dn_w = state_q == WAddr && w_pend_q;
    wire dn_r = state_q == RWait;
    wire dn_b = state_q == WWait;
    for (genvar j = 0; j < 3; j++) begin : gen_lite
        wire sel = lite && k == 2'(j);
        assign l_awaddr[j*32 +: 32] = addr_q;
        assign l_araddr[j*32 +: 32] = addr_q;
        assign l_wdata[j*32 +: 32] = wdata_q;
        assign l_wstrb[j*4 +: 4] = wstrb_q;
        assign l_awvalid[j] = sel && dn_aw;
        assign l_wvalid[j] = sel && dn_w;
        assign l_arvalid[j] = sel && dn_ar;
        assign l_rready[j] = sel && dn_r;
        assign l_bready[j] = sel && dn_b;
    end
    wire ddr = tgt_q == TDdr;
    assign d_awid = id_q;
    assign d_arid = id_q;
    assign d_awaddr = addr_q;
    assign d_araddr = addr_q;
    assign d_awlen = 8'd0;
    assign d_arlen = BurstRead ? len_q : 8'd0;
    assign d_awsize = size_q;
    assign d_arsize = size_q;
    assign d_awburst = 2'b01;
    assign d_arburst = BurstRead ? arburst_q : 2'b01;
    assign d_wdata = wdata_q;
    assign d_wstrb = wstrb_q;
    assign d_wlast = 1'b1;
    assign d_awvalid = ddr && dn_aw;
    assign d_wvalid = ddr && dn_w;
    assign d_arvalid = ddr && dn_ar;
    assign d_rready = ddr && dn_r;
    assign d_bready = ddr && dn_b;

    wire t_awready = ddr ? d_awready : l_awready[k];
    wire t_wready = ddr ? d_wready : l_wready[k];
    wire t_arready = ddr ? d_arready : l_arready[k];
    wire t_rvalid = ddr ? d_rvalid : l_rvalid[k];
    wire [31:0] t_rdata = ddr ? d_rdata : l_rdata[k*32 +: 32];
    wire [1:0] t_rresp = ddr ? d_rresp : l_rresp[k*2 +: 2];
    wire t_bvalid = ddr ? d_bvalid : l_bvalid[k];
    wire [1:0] t_bresp = ddr ? d_bresp : l_bresp[k*2 +: 2];

    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            state_q <= Idle; tgt_q <= TNone; id_q <= 0; addr_q <= 0; wdata_q <= 0; rdata_q <= 0;
            wstrb_q <= 0; size_q <= 0; resp_q <= 0; bad_len_q <= 0; aw_pend_q <= 0; w_pend_q <= 0; first_w_q <= 0;
            len_q <= 0; fcnt_q <= 0; arburst_q <= 0; rlast_q <= 0;
        end else case (state_q)
            Idle: begin
                if (s_arvalid && BurstRead) begin
                    // F1 unmapped, F2 Lite with LEN!=0: local; F3 Lite LEN=0, F4 DDR: forwarded
                    tgt_q <= decode(s_araddr); id_q <= s_arid; addr_q <= s_araddr; size_q <= s_arsize;
                    len_q <= s_arlen; fcnt_q <= 0; arburst_q <= s_arburst;
                    bad_len_q <= decode(s_araddr) != TDdr && s_arlen != 0;
                    if (decode(s_araddr) == TNone || (decode(s_araddr) != TDdr && s_arlen != 0)) begin
                        rdata_q <= 0; resp_q <= decode(s_araddr) == TNone ? 2'b11 : 2'b10; state_q <= RResp;
                    end else state_q <= RAddr;
                end else if (s_arvalid) begin
                    tgt_q <= decode(s_araddr); id_q <= s_arid; addr_q <= s_araddr; size_q <= s_arsize;
                    bad_len_q <= s_arlen != 0;
                    if (decode(s_araddr) == TNone || s_arlen != 0) begin
                        rdata_q <= 0; resp_q <= decode(s_araddr) == TNone ? 2'b11 : 2'b10; state_q <= RResp;
                    end else state_q <= RAddr;
                end else if (s_awvalid) begin
                    tgt_q <= decode(s_awaddr); id_q <= s_awid; addr_q <= s_awaddr; size_q <= s_awsize;
                    bad_len_q <= s_awlen != 0; first_w_q <= 1; state_q <= WData;
                end
            end
            RAddr: if (t_arready) state_q <= RWait;
            RWait: if (t_rvalid) begin
                rdata_q <= t_rdata; resp_q <= t_rresp; state_q <= RResp;
                if (BurstRead) rlast_q <= ddr ? d_rlast : 1'b1;
            end
            RResp: if (s_rready) begin
                if (!BurstRead) state_q <= Idle;
                else if (local_resp ? fcnt_q == len_q : (rlast_q || fcnt_q == len_q)) state_q <= Idle;
                else begin fcnt_q <= fcnt_q + 8'd1; if (!local_resp) state_q <= RWait; end
            end
            WData: if (s_wvalid) begin
                first_w_q <= 0;
                if (first_w_q) begin wdata_q <= s_wdata; wstrb_q <= s_wstrb; end
                if (s_wlast) begin
                    if (local_resp) begin resp_q <= local_code; state_q <= WResp; end
                    else begin aw_pend_q <= 1; w_pend_q <= 1; state_q <= WAddr; end
                end
            end
            WAddr: begin
                if (aw_pend_q && t_awready) aw_pend_q <= 0;
                if (w_pend_q && t_wready) w_pend_q <= 0;
                if ((!aw_pend_q || t_awready) && (!w_pend_q || t_wready)) state_q <= WWait;
            end
            WWait: if (t_bvalid) begin resp_q <= t_bresp; state_q <= WResp; end
            WResp: if (s_bready) state_q <= Idle;
            default: state_q <= Idle;
        endcase
    end
`ifndef SYNTHESIS
    always @(posedge clk_i) if (!rst_i) begin
        if (!BurstRead && ddr && state_q == RWait && d_rvalid && (d_rid !== id_q || !d_rlast)) $fatal(1, "FABRIC_DDR_RID_RLAST");
        if (BurstRead && ddr && state_q == RWait && d_rvalid) begin
            if (d_rid !== id_q) $fatal(1, "FABRIC_DDR_RID_RLAST");
            if (d_rlast && fcnt_q != len_q) $fatal(1, "FABRIC_DDR_RLAST_EARLY");
            if (!d_rlast && fcnt_q == len_q) $fatal(1, "FABRIC_DDR_RLAST_MISSING");
        end
        if (ddr && state_q == WWait && d_bvalid && d_bid !== id_q) $fatal(1, "FABRIC_DDR_BID");
        // BurstRead: the bridge may already present the next beat of a forwarded DDR burst while RResp holds this one
        if ((|l_rvalid || |l_bvalid || (d_rvalid && !(BurstRead && ddr && state_q == RResp && !local_resp && !rlast_q && fcnt_q != len_q)) || d_bvalid) &&
            state_q != RWait && state_q != WWait)
            $fatal(1, "FABRIC_UNSOLICITED_RESPONSE");
    end
`endif
endmodule
