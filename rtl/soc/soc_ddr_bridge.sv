// AXI-B1 shared-DDR window bridge (ICD section 7).
// CPU side: AXI4 slave, 32 bit, cpu clock, one transaction at a time; window offset = addr - Base.
// Crossing: four-phase request/acknowledge, two-flop synchronisers each way (the v5_soc_bridge
// scheme). Held request/response registers change only while the other side is not sampling them.
// DDR side: AXI4 master, 256 bit, core clock: one single-beat 32-byte access per CPU word,
// WSTRB selects the word lanes, RREADY/BREADY are constant 1 (HMIC rule), ID 0.
// LineBuf (Linux MMU P2, docs/linux/MMU_PERF.md; 0 = unchanged): every DDR read already returns the whole
// aligned 32-byte line. It is kept in the CPU domain ({line, valid}); a later in-range single-beat read of the
// same line is answered locally without the clock-domain round trip. A write to that line (accepted AW)
// invalidates it. Only lines wholly inside [Base, LineBufLimit) fill or hit: the CPU's D-cacheable DDR window
// (the integrator passes the D-cache DdrCacheLimit, not the executable limit). Reads outside it (uncached DMA
// buffers) always go to DDR, so another DDR master may write there; inside it this bridge must be the only writer,
// as for the write-through D-cache. Only OKAY reads fill; a CPU reset clears it. CPU-side protocol unchanged.
// BurstRead (docs/linux/BURST_DESIGN.md 4.2, 4.3.1, 6; 0 = unchanged): an in-range INCR LEN=7 SIZE=2 read of an
// aligned line is one DDR line read; the line is copied into the CPU domain on the acknowledge (as LineBuf does)
// and sent as 8 beats, all with the DDR response, RLAST on the 8th. It neither looks up nor fills the line buffer.
// Any other LEN!=0 read, and a LEN=0 read with SIZE>2 or a WRAP/reserved burst, is answered locally with LEN+1
// SLVERR beats (DECERR when out of range) without a DDR access.
module soc_ddr_bridge #(
    parameter integer IdW = 4,
    parameter bit LineBuf = 0,
    parameter bit BurstRead = 0,
    parameter logic [31:0] LineBufLimit = 32'h0,   // LineBuf: end of the D-cacheable window (absolute, line aligned)
    parameter logic [31:0] Base = 32'hc0000000,
    parameter logic [31:0] DdrBytes = 32'h40000000
) (
    input wire clk_c, rst_c,
    input wire [IdW-1:0] s_awid, input wire [31:0] s_awaddr, input wire [7:0] s_awlen,
    input wire [2:0] s_awsize, input wire [1:0] s_awburst, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wlast, input wire s_wvalid, output wire s_wready,
    output wire [IdW-1:0] s_bid, output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [IdW-1:0] s_arid, input wire [31:0] s_araddr, input wire [7:0] s_arlen,
    input wire [2:0] s_arsize, input wire [1:0] s_arburst, input wire s_arvalid, output wire s_arready,
    output wire [IdW-1:0] s_rid, output wire [31:0] s_rdata, output wire [1:0] s_rresp,
    output wire s_rlast, output wire s_rvalid, input wire s_rready,
    input wire clk_n, rst_n_n, mem_ready_n,
    output wire [31:0] m_awaddr, output wire [7:0] m_awlen, output wire [2:0] m_awsize,
    output wire [1:0] m_awburst, output wire m_awvalid, input wire m_awready,
    output wire [255:0] m_wdata, output wire [31:0] m_wstrb, output wire m_wlast,
    output wire m_wvalid, input wire m_wready,
    input wire [1:0] m_bresp, input wire m_bvalid, output wire m_bready,
    output wire [31:0] m_araddr, output wire [7:0] m_arlen, output wire [2:0] m_arsize,
    output wire [1:0] m_arburst, output wire m_arvalid, input wire m_arready,
    input wire [255:0] m_rdata, input wire [1:0] m_rresp, input wire m_rlast,
    input wire m_rvalid, output wire m_rready
);
    // ---------------- CPU domain ----------------
    typedef enum logic [2:0] {CIdle, CWData, CReq, CResp} cstate_t;
    cstate_t cst;
    logic write_q, bad_q, c_req;
    logic [1:0] bad_code_q, resp_q;
    logic [IdW-1:0] id_q;
    logic [31:0] off_q, rdata_q;
    // CDC hold registers: no CPU reset (BURST_DESIGN 4.10 RF1). They change only in CIdle (after busy_c fell)
    // and CWData/CResp, never while the DDR side uses them, also across a CPU-only reset; power-up value unused.
    logic h_we = 0;
    logic [29:0] h_off = 0;
    logic [31:0] h_wdata = 0;
    logic [3:0] h_wstrb = 0;
    (* syn_preserve = 1 *) logic [1:0] ack_sync, busy_sync;
    wire ack_c = ack_sync[1];
    // NPU side still busy (e.g. a request issued before a CPU-only reset): never start a new one
    wire busy_c = busy_sync[1];
    logic n_busy;
    logic n_ack;
    logic [31:0] n_hold;
    logic [255:0] n_line;
    logic [1:0] n_resp;
    logic lb_valid;
    logic [24:0] lb_tag;
    logic [255:0] lb_data;
    logic burst_q;                      // BurstRead: the current read is a line burst (beats from bq_data)
    logic [7:0] blen_q, bcnt_q;         // BurstRead: read LEN and beats already sent
    logic [255:0] bq_data;
    wire [31:0] ar_off = s_araddr - Base;
    wire [31:0] aw_off = s_awaddr - Base;
    wire ar_range_bad = s_araddr < Base || ar_off >= DdrBytes;
    wire aw_range_bad = s_awaddr < Base || aw_off >= DdrBytes;
    wire ar_ok = !ar_range_bad && s_arlen == 0 && s_arsize <= 2;
    wire ar_burst_ok = s_arlen == 7 && s_arsize == 2 && s_arburst == 2'b01 && s_araddr[4:0] == 0;
    wire ar_single_bad = s_arsize > 2 || s_arburst[1];     // LEN=0 with SIZE>2, WRAP or reserved
    // line wholly inside [Base, LineBufLimit): Base and LineBufLimit are line aligned (checked below)
    wire ar_lb_win = LineBuf && !ar_range_bad && {1'b0, s_araddr[31:5], 5'b0} + 33'd32 <= {1'b0, LineBufLimit};
    wire lb_hit = ar_lb_win && lb_valid && lb_tag == ar_off[29:5];
    logic h_lb_win;
    assign s_arready = !rst_c && cst == CIdle && !ack_c && !busy_c;
    assign s_awready = !rst_c && cst == CIdle && !ack_c && !busy_c && !s_arvalid;
    assign s_wready = !rst_c && cst == CWData;
    assign s_rvalid = !rst_c && cst == CResp && !write_q;
    assign s_bvalid = !rst_c && cst == CResp && write_q;
    assign s_rid = id_q;
    assign s_bid = id_q;
    assign s_rdata = BurstRead && burst_q ? bq_data[bcnt_q[2:0]*32 +: 32] : rdata_q;
    assign s_rresp = resp_q;
    assign s_bresp = resp_q;
    assign s_rlast = !BurstRead || bcnt_q == blen_q;
    always_ff @(posedge clk_c) begin
        if (rst_c) begin ack_sync <= 2'b11; busy_sync <= 2'b11; end
        else begin ack_sync <= {ack_sync[0], n_ack}; busy_sync <= {busy_sync[0], n_busy}; end
    end
    always_ff @(posedge clk_c) begin
        if (rst_c) begin
            cst <= CIdle; write_q <= 0; bad_q <= 0; bad_code_q <= 0; resp_q <= 0; id_q <= 0; off_q <= 0;
            rdata_q <= 0; c_req <= 0;
            lb_valid <= 0; lb_tag <= 0; lb_data <= 0; h_lb_win <= 0;
            burst_q <= 0; blen_q <= 0; bcnt_q <= 0; bq_data <= 0;
        end else case (cst)
            CIdle: begin
                if (s_arvalid && s_arready && BurstRead) begin
                    id_q <= s_arid; write_q <= 0; burst_q <= 0; blen_q <= 0; bcnt_q <= 0;
                    if (ar_range_bad || (s_arlen != 0 && !ar_burst_ok)) begin
                        // B1 out of range (DECERR), B5 other LEN!=0 (SLVERR): LEN+1 local beats
                        resp_q <= ar_range_bad ? 2'b11 : 2'b10; rdata_q <= 0; blen_q <= s_arlen; cst <= CResp;
                    end else if (s_arlen != 0) begin
                        // B4 line burst: no line buffer lookup or fill
                        h_we <= 0; h_off <= ar_off[29:0]; c_req <= 1; cst <= CReq; h_lb_win <= 0;
                        burst_q <= 1; blen_q <= 8'd7;
                    end else if (ar_single_bad) begin
                        resp_q <= 2'b10; rdata_q <= 0; cst <= CResp;                          // B2
                    end else if (lb_hit) begin
                        resp_q <= 2'b00; rdata_q <= lb_data[ar_off[4:2]*32 +: 32]; cst <= CResp;   // B3
                    end else begin
                        h_we <= 0; h_off <= ar_off[29:0]; c_req <= 1; cst <= CReq; h_lb_win <= ar_lb_win;
                    end
                end else if (s_arvalid && s_arready) begin
                    id_q <= s_arid; write_q <= 0;
                    if (ar_range_bad || s_arlen != 0 || s_arsize > 2) begin
                        resp_q <= ar_range_bad ? 2'b11 : 2'b10; rdata_q <= 0; cst <= CResp;
                    end else if (ar_ok && lb_hit) begin
                        resp_q <= 2'b00; rdata_q <= lb_data[ar_off[4:2]*32 +: 32]; cst <= CResp;
                    end else begin
                        h_we <= 0; h_off <= ar_off[29:0]; c_req <= 1; cst <= CReq; h_lb_win <= ar_lb_win;
                    end
                end else if (s_awvalid && s_awready) begin
                    id_q <= s_awid; write_q <= 1; off_q <= aw_off;
                    if (aw_off[29:5] == lb_tag) lb_valid <= 0;
                    bad_q <= aw_range_bad || s_awlen != 0 || s_awsize > 2;
                    bad_code_q <= aw_range_bad ? 2'b11 : 2'b10;
                    cst <= CWData;
                end
            end
            CWData: if (s_wvalid) begin
                // a LEN!=0 burst is drained beat by beat and answered with SLVERR
                if (s_wlast) begin
                    if (bad_q) begin resp_q <= bad_code_q; rdata_q <= 0; cst <= CResp; end
                    else begin h_we <= 1; h_off <= off_q[29:0]; h_wdata <= s_wdata; h_wstrb <= s_wstrb; c_req <= 1; cst <= CReq; end
                end
            end
            CReq: if (ack_c) begin
                rdata_q <= write_q ? 32'b0 : n_hold; resp_q <= n_resp; c_req <= 0; cst <= CResp;
                // n_line is stable while the acknowledge is held (same rule as n_hold); not updated on a not-ready error
                if (BurstRead && burst_q) bq_data <= n_resp == 2'b00 ? n_line : 256'b0;
                if (LineBuf && !write_q && !burst_q && n_resp == 2'b00 && h_lb_win) begin
                    lb_valid <= 1; lb_tag <= h_off[29:5]; lb_data <= n_line;
                end
            end
            CResp: if (write_q ? s_bready : s_rready) begin
                if (write_q || !BurstRead || bcnt_q == blen_q) begin h_we <= 0; cst <= CIdle; burst_q <= 0; end
                else bcnt_q <= bcnt_q + 8'd1;
            end
            default: cst <= CIdle;
        endcase
    end
    // ---------------- DDR (core) domain ----------------
    (* syn_preserve = 1 *) logic [1:0] req_sync;
    wire req_n = req_sync[1];
    typedef enum logic [1:0] {NIdle, NWrite, NRead, NDone} nstate_t;
    nstate_t nst;
    logic aw_v, w_v, ar_v;
    wire [2:0] word = h_off[4:2];
    assign n_busy = nst != NIdle || n_ack;
    assign m_awaddr = {2'b00, h_off[29:5], 5'b0};
    assign m_araddr = {2'b00, h_off[29:5], 5'b0};
    assign m_awlen = 8'd0;
    assign m_arlen = 8'd0;
    assign m_awsize = 3'd5;
    assign m_arsize = 3'd5;
    assign m_awburst = 2'b01;
    assign m_arburst = 2'b01;
    assign m_awvalid = aw_v;
    assign m_wvalid = w_v;
    assign m_arvalid = ar_v;
    assign m_wdata = {8{h_wdata}};
    assign m_wstrb = {28'b0, h_wstrb} << {word, 2'b00};
    assign m_wlast = 1'b1;
    assign m_bready = 1'b1;
    assign m_rready = 1'b1;
    always_ff @(posedge clk_n or negedge rst_n_n) begin
        if (!rst_n_n) begin
            req_sync <= 2'b00; n_ack <= 0; n_hold <= 0; n_line <= 0; n_resp <= 0; nst <= NIdle; aw_v <= 0; w_v <= 0; ar_v <= 0;
        end else begin
            req_sync <= {req_sync[0], c_req};
            case (nst)
                NIdle: if (req_n && !n_ack) begin
                    if (!mem_ready_n) begin n_resp <= 2'b10; n_hold <= 0; n_ack <= 1; nst <= NDone; end
                    else if (h_we) begin aw_v <= 1; w_v <= 1; nst <= NWrite; end
                    else begin ar_v <= 1; nst <= NRead; end
                end
                NWrite: begin
                    if (m_awvalid && m_awready) aw_v <= 0;
                    if (m_wvalid && m_wready) w_v <= 0;
                    if (m_bvalid) begin n_resp <= m_bresp; n_hold <= 0; n_ack <= 1; nst <= NDone; end
                end
                NRead: begin
                    if (m_arvalid && m_arready) ar_v <= 0;
                    if (m_rvalid) begin
                        n_resp <= m_rresp; n_hold <= m_rdata[word*32 +: 32]; n_ack <= 1; nst <= NDone;
                        if (LineBuf || BurstRead) n_line <= m_rdata;
                    end
                end
                NDone: if (!req_n) begin n_ack <= 0; nst <= NIdle; end
                default: nst <= NIdle;
            endcase
        end
    end
`ifndef SYNTHESIS
    initial if (LineBuf && (LineBufLimit <= Base || LineBufLimit[4:0] != 0 || Base[4:0] != 0 ||
                            {1'b0, LineBufLimit} > {1'b0, Base} + {1'b0, DdrBytes}))
        $fatal(1, "DDRB_LINEBUF_WINDOW Base=%h LineBufLimit=%h DdrBytes=%h", Base, LineBufLimit, DdrBytes);
    initial if (BurstRead && (Base[4:0] != 0 || DdrBytes[4:0] != 0)) $fatal(1, "DDRB_BURST_ALIGN Base=%h DdrBytes=%h", Base, DdrBytes);
    always @(posedge clk_c) if (!rst_c && !BurstRead && (burst_q || blen_q != 0)) $fatal(1, "DDRB_BURST_DISABLED_ACTIVE");
    always @(posedge clk_n) if (rst_n_n) begin
        if (m_bvalid && nst != NWrite) $fatal(1, "DDRB_UNSOLICITED_B");
        if (m_rvalid && nst != NRead) $fatal(1, "DDRB_UNSOLICITED_R");
        if (m_bvalid && (aw_v || w_v)) $fatal(1, "DDRB_B_BEFORE_AW_W");
        if (m_rvalid && nst == NRead && !m_rlast) $fatal(1, "DDRB_RLAST");
    end
    // BURST_DESIGN 4.10: an address/data channel waiting for READY keeps its payload (AXI, ICD 7.2 hold rule),
    // also across a CPU-only reset.
    logic hold_ar, hold_aw, hold_w;
    logic [31:0] hold_araddr, hold_awaddr, hold_wstrb;
    logic [255:0] hold_wdata;
    always @(posedge clk_n) if (!rst_n_n) begin hold_ar <= 0; hold_aw <= 0; hold_w <= 0; end
    else begin
        if (hold_ar && (!m_arvalid || m_araddr !== hold_araddr)) $fatal(1, "DDRB_HOLD_CHANGED ar %h -> %h", hold_araddr, m_araddr);
        if (hold_aw && (!m_awvalid || m_awaddr !== hold_awaddr)) $fatal(1, "DDRB_HOLD_CHANGED aw %h -> %h", hold_awaddr, m_awaddr);
        if (hold_w && (!m_wvalid || m_wdata !== hold_wdata || m_wstrb !== hold_wstrb)) $fatal(1, "DDRB_HOLD_CHANGED w");
        hold_ar <= m_arvalid && !m_arready; hold_aw <= m_awvalid && !m_awready; hold_w <= m_wvalid && !m_wready;
        hold_araddr <= m_araddr; hold_awaddr <= m_awaddr; hold_wdata <= m_wdata; hold_wstrb <= m_wstrb;
    end
`endif
endmodule
