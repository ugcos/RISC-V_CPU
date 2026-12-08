// Linux C1 unit test for cpu_mem_router (docs/linux/I_DDR_INTERFACE.md section 12.1).
// Mode 0: DdrExecEnable=1. Mode 1: DdrExecEnable=0 (A-OFF). Mode 2: D master straight on soc_cpu_axi_master
// (reference for the mode-1 D trace). Plusargs: seed=, n_i= (DDR I requests), n_d= (D requests).
// Burst=1 (tb_cpu_mem_router_burst, BURST_DESIGN 4.3.5): router BurstRead=1; 70% of DDR I requests are line bursts
// (4 64-bit responses), 40% of D reads are line bursts (8 responses); the slave serves LEN=7 with per-beat errors.
// I master: I-cache-like (one request at a time, VALID held until handshake), DDR / local RAM / error targets.
// D master: one request at a time, VALID held. AXI slave: AR/AW/W READY random per channel (probability per
// seed from {100,50,20}%), R/B after 0-40 cycles, per-read / per-write error injection, behavioral memory.
// Reference: shadow memory updated on D write responses (the only writer) -> expected I/D read data; injection
// records -> expected error bits. Independent checks of IDs, addresses, pairing, stability, fairness, watchdog.
`timescale 1ns/1ps
module tb_cpu_mem_router_core #(parameter int Mode = 0, parameter bit Burst = 0);
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int unsigned seed = 1, n_i = 5000, n_d = 5000;
    int errors = 0;
    longint checks = 0, cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;
    task automatic fail(input string m); errors++; $display("ERROR t=%0d %s", cyc, m); if (errors > 20) $fatal(1, "too many errors"); endtask
    task automatic ck(input bit c, input string m); checks++; if (!c) fail(m); endtask
    // ---------------- deterministic per-stream random ----------------
    function automatic logic [31:0] nx(ref logic [31:0] s); s ^= s << 13; s ^= s >> 17; s ^= s << 5; return s; endfunction
    logic [31:0] r_cfg, r_im, r_dm, r_ar, r_aw, r_w, r_rd, r_bd, r_inj, r_injd, r_uir, r_udr, r_ram, r_junk;
    int p_ar, p_aw, p_w, p_uir, p_udr;
    function automatic int pick3(ref logic [31:0] s); int v; v = nx(s) % 3; return v == 0 ? 100 : v == 1 ? 50 : 20; endfunction
    function automatic logic [31:0] init_f(input logic [31:0] a); return ({a[31:2], 2'b0} * 32'h9E3779B1) ^ 32'h5A5A1234; endfunction
    logic [31:0] shadow [logic [31:0]];
    logic [31:0] smem [logic [31:0]];
    function automatic logic [31:0] sh_rd(input logic [31:0] a); return shadow.exists(a) ? shadow[a] : init_f(a); endfunction
    function automatic logic [31:0] sm_rd(input logic [31:0] a); return smem.exists(a) ? smem[a] : init_f(a); endfunction
    function automatic logic [31:0] merge(input logic [31:0] o, d, input logic [3:0] m);
        for (int b = 0; b < 4; b++) if (m[b]) o[8*b +: 8] = d[8*b +: 8];
        return o;
    endfunction
    // ---------------- DUT ports ----------------
    logic ui_valid = 0, ui_id = 0, ui_ready = 0, ui_burst = 0;
    logic [31:0] ui_addr = 0;
    wire ui_ready_o, ui_valid_o, ui_id_o;
    wire [63:0] ui_data_o; wire [1:0] ui_error_o;
    wire ri_valid_o, ri_id_o, ri_ready_o; wire [31:0] ri_addr_o;
    logic ri_ready = 0, ri_valid = 0, ri_id = 0; logic [63:0] ri_data = 0;
    logic d_valid = 0, d_write = 0, d_ready = 0, d_burst = 0;
    logic [31:0] d_addr = 0, d_data = 0; logic [3:0] d_mask = 0; logic [2:0] d_owner = 0;
    wire d_ready_o, d_valid_o, d_error_o; wire [31:0] d_data_o; wire [2:0] d_owner_o;
    wire idle_o;
    wire [3:0] awid, arid; wire [31:0] awaddr, araddr, wdata; wire [7:0] awlen, arlen;
    wire [2:0] awsize, arsize; wire [1:0] awburst, arburst; wire [3:0] wstrb;
    wire awvalid, wvalid, wlast, bready, arvalid, rready;
    logic [3:0] bid = 0, rid = 0; logic [1:0] bresp = 0, rresp = 0; logic bvalid = 0, rvalid = 0, rlast = 0;
    logic [31:0] rdata = 0;
    logic ar_r = 0, aw_r = 0, w_r = 0;
    typedef enum logic [2:0] {SIdle, SWr, SRdDly, SRResp, SWrDly, SBResp, SRDly2} sstate_t;
    bit burst_err [8];
    sstate_t s_state = SIdle;
    logic aw_done = 0, w_done = 0;
    wire arready = s_state == SIdle && ar_r;
    wire awready = (s_state == SIdle || s_state == SWr) && !aw_done && aw_r;
    wire wready = (s_state == SIdle || s_state == SWr) && !w_done && w_r;
    generate if (Mode != 2) begin : g_router
        cpu_mem_router #(.DdrExecEnable(Mode == 0), .BurstRead(Burst)) dut (
            .clk_i(clk), .rst_i(rst),
            .ui_valid_i(ui_valid), .ui_ready_o(ui_ready_o), .ui_addr_i(ui_addr), .ui_id_i(ui_id), .ui_burst_i(ui_burst),
            .ui_valid_o(ui_valid_o), .ui_ready_i(ui_ready), .ui_data_o(ui_data_o), .ui_error_o(ui_error_o), .ui_id_o(ui_id_o),
            .ri_valid_o(ri_valid_o), .ri_ready_i(ri_ready), .ri_addr_o(ri_addr_o), .ri_id_o(ri_id_o),
            .ri_valid_i(ri_valid), .ri_ready_o(ri_ready_o), .ri_data_i(ri_data), .ri_error_i(2'b00), .ri_id_i(ri_id),
            .d_valid_i(d_valid), .d_ready_o(d_ready_o), .d_addr_i(d_addr), .d_data_i(d_data), .d_write_i(d_write),
            .d_mask_i(d_mask), .d_owner_i(d_owner), .d_burst_i(d_burst),
            .d_valid_o(d_valid_o), .d_ready_i(d_ready), .d_data_o(d_data_o), .d_error_o(d_error_o), .d_owner_o(d_owner_o),
            .idle_o(idle_o),
            .m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awsize(awsize), .m_awburst(awburst),
            .m_awvalid(awvalid), .m_awready(awready), .m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast),
            .m_wvalid(wvalid), .m_wready(wready), .m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
            .m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arsize(arsize), .m_arburst(arburst),
            .m_arvalid(arvalid), .m_arready(arready), .m_rid(rid), .m_rdata(rdata), .m_rresp(rresp),
            .m_rlast(rlast), .m_rvalid(rvalid), .m_rready(rready));
    end else begin : g_direct
        assign ui_ready_o = 0, ui_valid_o = 0, ui_id_o = 0, ui_data_o = 0, ui_error_o = 0;
        assign ri_valid_o = 0, ri_id_o = 0, ri_ready_o = 0, ri_addr_o = 0;
        soc_cpu_axi_master dut (.clk_i(clk), .rst_i(rst),
            .n_valid_i(d_valid), .n_ready_o(d_ready_o), .n_addr_i(d_addr), .n_data_i(d_data), .n_write_i(d_write),
            .n_mask_i(d_mask), .n_owner_i(d_owner), .n_src_i(1'b0), .n_burst_i(1'b0), .n_src_o(), .n_last_o(), .idle_o(idle_o),
            .n_valid_o(d_valid_o), .n_ready_i(d_ready), .n_data_o(d_data_o), .n_error_o(d_error_o), .n_owner_o(d_owner_o),
            .m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awsize(awsize), .m_awburst(awburst),
            .m_awvalid(awvalid), .m_awready(awready), .m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast),
            .m_wvalid(wvalid), .m_wready(wready), .m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
            .m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arsize(arsize), .m_arburst(arburst),
            .m_arvalid(arvalid), .m_arready(arready), .m_rid(rid), .m_rdata(rdata), .m_rresp(rresp),
            .m_rlast(rlast), .m_rvalid(rvalid), .m_rready(rready));
    end endgenerate
    // ---------------- coverage / bookkeeping ----------------
    typedef enum logic [1:0] {TDdr, TRam, TErr} tgt_t;
    typedef enum logic [1:0] {MGap, MReq, MWait} mstate_t;
    mstate_t im = MGap, dm = MGap;
    tgt_t im_tgt;
    logic [31:0] im_addr; logic im_id; bit im_burst = 0; int im_beat = 0;
    bit dm_burst = 0; int dm_beat = 0; int cov_iburst = 0, cov_dburst = 0, cov_burst_err = 0;
    int dm_sync_left = 0; bit dm_sync_done = 0;
    int im_gap = 2, dm_gap = 3, im_issued = 0, im_ddr_issued = 0, im_ddr_done = 0, im_done = 0, dm_issued = 0, dm_done = 0, dm_writes = 0;
    longint im_t0, dm_t0;
    int i_wait = 0, i_wait_d = 0, d_wait_i = 0, max_ins_d = 0, max_ins_i = 0, both_wait = 0;
    int cov_iid [2], cov_own [8];
    int cov_first = 0, cov_second = 0, cov_both = 0, cov_ty [4], cov_dr = 0, cov_dw = 0, cov_ram = 0, cov_err = 0;
    int hold_i = 0, hold_d = 0, run_i = 0, run_d = 0;
    bit inj_i [$], inj_d [$];
    int pair_idx = 0; logic [1:0] pat_q; logic [1:0] ty_q [2];
    logic [31:0] trace = 32'h811C9DC5; int trace_n = 0;
    function automatic void tr(input logic [31:0] v); trace = (trace ^ v) * 32'h01000193; endfunction
    localparam logic [31:0] DdrBase = 32'hC0000000, ExecLimit = 32'hD0000000;
    wire mode_i = Mode != 2;
    // ---------------- I master ----------------
    always @(posedge clk) if (!rst) begin
        int v; bit i_fin;
        ui_ready <= (nx(r_uir) % 100) < p_uir;
        case (im)
            MGap: if (mode_i && im_ddr_issued < n_i) begin
                if (im_gap != 0) im_gap <= im_gap - 1;
                else begin
                    v = nx(r_im) % 100;
                    im_tgt = v < 80 ? TDdr : v < 90 ? TRam : TErr;
                    if (im_tgt == TDdr) im_ddr_issued++;
                    if (im_tgt == TDdr) im_addr = (nx(r_im) % 200 == 0) ? ExecLimit - 8 : DdrBase + (nx(r_im) & 32'h0000fff8);
                    else if (im_tgt == TRam) im_addr = 32'h80000000 + (nx(r_im) & 32'h00007ff8);
                    else im_addr = nx(r_im) & 1 ? ExecLimit + (nx(r_im) & 32'h0000fff8) : 32'h90000000 + (nx(r_im) & 32'hfff8);
                    im_id = nx(r_im) & 1;
                    im_burst = Burst && im_tgt == TDdr && (nx(r_im) % 10) < 7;
                    if (im_burst) im_addr[4:0] = 0;
                    im_beat = 0;
                    ui_valid <= 1; ui_addr <= im_addr; ui_id <= im_id; ui_burst <= im_burst;
                    im <= MReq; im_t0 = cyc; im_issued++;
                end
            end
            MReq: begin
                ck(ui_valid && ui_addr == im_addr && ui_id == im_id, "I request changed before handshake");
                if (cyc - im_t0 > 2000) fail("I watchdog: VALID to handshake");
                if (ui_ready_o) begin
                    ui_valid <= 0; ui_burst <= 0; im <= MWait; im_t0 = cyc;
                end
            end
            MWait: begin
                if (cyc - im_t0 > 4000) fail("I watchdog: handshake to response");
                if (ui_valid_o && ui_ready) begin
                    ck(ui_id_o == im_id, "I response id");
                    i_fin = !im_burst || im_tgt != TDdr || Mode == 1 || im_beat == 3;
                    if (im_tgt == TRam) begin
                        ck(ui_data_o == {~im_addr, im_addr} && ui_error_o == 0, "I RAM response");
                        cov_ram++;
                    end else if (im_tgt == TErr || Mode == 1) begin
                        ck(ui_data_o == 0 && ui_error_o == 2'b11, "I local error response");
                        cov_err++;
                        if (im_tgt == TDdr) im_ddr_done++;
                    end else if (im_burst) begin
                        // response p of a line burst: {beat 2p+1, beat 2p}
                        bit e0, e1; logic [31:0] a0;
                        a0 = im_addr + 8 * im_beat;
                        if (inj_i.size() < 2) fail($sformatf("I burst response %0d with %0d recorded beats", im_beat, inj_i.size()));
                        else begin
                            e0 = inj_i.pop_front(); e1 = inj_i.pop_front();
                            ck(ui_error_o == {e1, e0}, $sformatf("I burst err %b expected %b%b addr %h", ui_error_o, e1, e0, a0));
                            ck(ui_data_o[31:0] == (e0 ? 32'd0 : sh_rd(a0)), $sformatf("I burst word0 %h addr %h", ui_data_o[31:0], a0));
                            ck(ui_data_o[63:32] == (e1 ? 32'd0 : sh_rd(a0 + 4)), $sformatf("I burst word1 %h addr %h", ui_data_o[63:32], a0));
                        end
                        if (im_beat != 3) begin im_beat++; im_t0 = cyc; end
                        else begin cov_iid[im_id]++; im_ddr_done++; cov_iburst++; end
                    end else begin
                        bit e0, e1;
                        if (inj_i.size() != 2) fail($sformatf("I response with %0d recorded reads", inj_i.size()));
                        else begin
                            e0 = inj_i.pop_front(); e1 = inj_i.pop_front();
                            ck(ui_error_o == {e1, e0}, $sformatf("I err %b expected %b%b addr %h", ui_error_o, e1, e0, im_addr));
                            ck(ui_data_o[31:0] == (e0 ? 32'd0 : sh_rd(im_addr)), $sformatf("I word0 %h addr %h", ui_data_o[31:0], im_addr));
                            ck(ui_data_o[63:32] == (e1 ? 32'd0 : sh_rd(im_addr + 4)), $sformatf("I word1 %h addr %h", ui_data_o[63:32], im_addr));
                        end
                        cov_iid[im_id]++; im_ddr_done++;
                    end
                    if (i_fin) begin
                        im_done++; im <= MGap; im_gap <= nx(r_im) % 4;
                    end
                end
            end
        endcase
        if (ui_valid_o && im != MWait) fail("I response without request");
    end
    // ---------------- D master ----------------
    always @(posedge clk) if (!rst) begin
        d_ready <= (nx(r_udr) % 100) < p_udr;
        case (dm)
            MGap: if (dm_issued < n_d) begin
                // Mode 0, 40% of requests: start VALID in the first cycle of a fresh I first-read wait, so I and D
                // request in the same cycle (tie). Falls back after 200 cycles.
                if (dm_gap == 0 && Mode == 0 && !dm_sync_done && dm_sync_left == 0) begin
                    dm_sync_done = 1;
                    if ((nx(r_dm) % 100) < 40) dm_sync_left = 200;
                end
                if (dm_gap != 0) dm_gap <= dm_gap - 1;
                else if (dm_sync_left != 0 && !(im == MReq && ui_valid && ui_ready_o && im_tgt == TDdr)) dm_sync_left--;
                else begin
                    dm_sync_left = 0; dm_sync_done = 0;
                    begin
                        bit w; logic [31:0] a;
                        w = (nx(r_dm) % 100) < 45;
                        a = (nx(r_dm) % 300 == 0) ? ExecLimit - 4 : DdrBase + (nx(r_dm) & 32'h0000fffc);
                        dm_burst = Burst && !w && (nx(r_dm) % 10) < 4;
                        if (dm_burst) a[4:0] = 0;
                        dm_beat = 0;
                        d_write <= w; d_addr <= a; d_burst <= dm_burst;
                    end
                    d_data <= nx(r_dm);
                    d_mask <= (nx(r_dm) % 15) + 1;
                    d_owner <= nx(r_dm) % 8;
                    d_valid <= 1; dm <= MReq; dm_t0 = cyc; dm_issued++;
                end
            end
            MReq: begin
                if (cyc - dm_t0 > 2000) fail("D watchdog: VALID to handshake");
                if (d_ready_o) begin
                    d_valid <= 0; d_burst <= 0; dm <= MWait; dm_t0 = cyc;
                end
            end
            MWait: begin
                if (cyc - dm_t0 > 4000) fail("D watchdog: handshake to response");
                if (d_valid_o && d_ready) begin
                    bit e;
                    ck(d_owner_o == d_owner, "D response owner");
                    if (dm_burst ? inj_d.size() == 0 : inj_d.size() != 1) fail($sformatf("D response with %0d recorded accesses", inj_d.size()));
                    else begin
                        e = inj_d.pop_front();
                        ck(d_error_o == e, $sformatf("D error %b expected %b", d_error_o, e));
                        if (d_write && !e) shadow[{d_addr[31:2], 2'b0}] = merge(sh_rd({d_addr[31:2], 2'b0}), d_data, d_mask);
                        if (!d_write && !e) ck(d_data_o == sh_rd({d_addr[31:2], 2'b0} + 4 * dm_beat),
                                               $sformatf("D read %h addr %h beat %0d", d_data_o, d_addr, dm_beat));
                    end
                    if (dm_burst && dm_beat != 7) begin dm_beat++; dm_t0 = cyc; end
                    else begin
                        if (dm_burst) cov_dburst++;
                        cov_own[d_owner]++; if (d_write) dm_writes++;
                        dm_done++; dm <= MGap; dm_gap <= nx(r_dm) % 4;
                    end
                end
            end
        endcase
        if (d_valid_o && dm != MWait) fail("D response without request");
    end
    // ---------------- local RAM I port model ----------------
    int ram_dly = 0; logic ram_busy = 0; logic [31:0] ram_addr;
    always @(posedge clk) if (!rst) begin
        if (!ram_busy) begin
            ri_ready <= (nx(r_ram) % 2) == 0;
            if (ri_valid_o && ri_ready) begin
                ram_busy <= 1; ri_ready <= 0; ram_addr <= ri_addr_o; ri_id <= ri_id_o; ram_dly <= nx(r_ram) % 3;
            end
        end else if (!ri_valid) begin
            if (ram_dly != 0) ram_dly <= ram_dly - 1;
            else begin ri_valid <= 1; ri_data <= {~ram_addr, ram_addr}; end
        end else if (ri_ready_o) begin ri_valid <= 0; ram_busy <= 0; end
        if (ri_valid_o && ram_busy) fail("RAM port: second request while busy");
    end
    // ---------------- AXI slave ----------------
    int rlast0_kind = -1, rlast0_at = 0, rd_seen [3];
    int s_dly; logic s_err; logic [1:0] s_ty; logic [31:0] s_addr, s_wdata; logic [3:0] s_strb, s_id; logic s_wr;
    int s_len = 0, s_beat = 0;
    logic [31:0] ar_prev, aw_prev, w_prev; logic [3:0] arid_prev, awid_prev, wstrb_prev; logic ar_hold = 0, aw_hold = 0, w_hold = 0;
    always @(posedge clk) if (!rst) begin
        ar_r <= (nx(r_ar) % 100) < p_ar; aw_r <= (nx(r_aw) % 100) < p_aw; w_r <= (nx(r_w) % 100) < p_w;
        // request stability while VALID && !READY (A-HOLD, request side)
        if (ar_hold) ck(arvalid && araddr == ar_prev && arid == arid_prev, "AR changed before handshake");
        if (aw_hold) ck(awvalid && awaddr == aw_prev && awid == awid_prev, "AW changed before handshake");
        if (w_hold) ck(wvalid && wdata == w_prev && wstrb == wstrb_prev, "W changed before handshake");
        ar_hold <= arvalid && !arready; aw_hold <= awvalid && !awready; w_hold <= wvalid && !wready;
        ar_prev <= araddr; arid_prev <= arid; aw_prev <= awaddr; awid_prev <= awid; w_prev <= wdata; wstrb_prev <= wstrb;
        // A-ONE at the slave
        if (s_state != SIdle && s_state != SWr && (arvalid || awvalid || wvalid)) fail("A-ONE: request while a transaction is in flight");
        if (s_state == SWr && (arvalid || (awvalid && aw_done) || (wvalid && w_done))) fail("A-ONE: extra request during write");
        if (arvalid && (awvalid || wvalid)) fail("read and write requested together");
        case (s_state)
            SIdle, SWr: begin
                if (arvalid && arready) begin
                    ck((arlen == 0 || (Burst && arlen == 7 && araddr[4:0] == 0)) && arsize == 2 && arburst == 1, "AR attributes");
                    s_addr = araddr; s_id = arid; s_wr = 0; s_len = arlen; s_beat = 0;
                    if (arlen == 7) begin
                        // line burst: one error decision per beat, recorded in beat order
                        if (arid[3]) ck(im == MWait && im_tgt == TDdr && im_burst && araddr == im_addr && arid[0] == im_id,
                                        $sformatf("I burst AR %h for %h", araddr, im_addr));
                        else begin
                            ck(dm == MWait && dm_burst && araddr == d_addr && arid[2:0] == d_owner, "D burst AR mismatch");
                            ck(!(im == MWait && im_tgt == TDdr && (pair_idx == 1 || inj_i.size() != 0)), "D granted inside an I transaction");
                            tr(cyc); tr(araddr); tr(arid); trace_n++;
                        end
                        for (int b = 0; b < 8; b++) begin
                            bit e; e = (nx(r_inj) % 100) < 4;
                            if (e) cov_burst_err++;
                            if (arid[3]) inj_i.push_back(e); else inj_d.push_back(e);
                            burst_err[b] = e;
                        end
                        s_err = burst_err[0]; s_ty = nx(r_inj) % 3;
                    end else if (arid[3]) begin
                        ck(Mode == 0, "A-OFF: I AXI read with DdrExecEnable=0");
                        ck(im == MWait && im_tgt == TDdr, "I AXI read without an outstanding DDR request");
                        ck(arid[2:1] == 0 && arid[0] == im_id, "A-ID: I read id");
                        ck(araddr == im_addr + (pair_idx ? 4 : 0), $sformatf("A-PAIR: read %0d addr %h for %h", pair_idx, araddr, im_addr));
                        if (pair_idx == 0) begin
                            int v; v = nx(r_inj) % 100;
                            pat_q = v < 6 ? 2'b01 : v < 12 ? 2'b10 : v < 18 ? 2'b11 : 2'b00;
                            ty_q[0] = nx(r_inj) % 3; ty_q[1] = nx(r_inj) % 3;
                            if (pat_q == 2'b01) cov_first++; if (pat_q == 2'b10) cov_second++; if (pat_q == 2'b11) cov_both++;
                        end
                        s_err = pat_q[pair_idx]; s_ty = ty_q[pair_idx];
                        if (s_err) cov_ty[s_ty]++;
                        inj_i.push_back(s_err);
                        pair_idx = !pair_idx;
                    end else begin
                        ck(dm == MWait && !d_write && araddr == d_addr && arid[2:0] == d_owner, "A-ID: D read mismatch");
                        ck(!(im == MWait && im_tgt == TDdr && (pair_idx == 1 || inj_i.size() == 2 || (Burst && inj_i.size() != 0))), "D granted inside an I pair (grant must be held to the 64-bit response)");
                        s_err = (nx(r_injd) % 100) < 6; s_ty = nx(r_injd) % 3;
                        if (s_err) cov_dr++;
                        inj_d.push_back(s_err);
                        tr(cyc); tr(araddr); tr(arid); trace_n++;
                    end
                    s_dly = nx(r_rd) % 41; s_state <= SRdDly;
                end else begin
                    if (awvalid && awready) begin
                        ck(awlen == 0 && awsize == 2 && awburst == 1 && !awid[3], "AW attributes / I write");
                        ck(dm == MWait && d_write && awaddr == d_addr && awid[2:0] == d_owner, "A-ID: D write mismatch");
                        ck(!(im == MWait && im_tgt == TDdr && (pair_idx == 1 || inj_i.size() == 2)), "D granted inside an I pair (grant must be held to the 64-bit response)");
                        s_addr = awaddr; s_id = awid;
                        tr(cyc); tr(awaddr); tr(awid); trace_n++;
                    end
                    if (wvalid && wready) begin
                        ck(wlast && wdata == d_data && wstrb == d_mask, "W payload");
                        s_wdata = wdata; s_strb = wstrb; tr(wdata); tr(wstrb);
                    end
                    if ((aw_done || (awvalid && awready)) && (w_done || (wvalid && wready))) begin
                        s_wr = 1; s_err = (nx(r_injd) % 100) < 6; s_ty = nx(r_injd) % 3;
                        if (s_err) cov_dw++;
                        inj_d.push_back(s_err);
                        s_dly = nx(r_bd) % 41; s_state <= SWrDly; aw_done <= 0; w_done <= 0;
                    end else begin
                        if (awvalid && awready) aw_done <= 1;
                        if (wvalid && wready) w_done <= 1;
                        if ((awvalid && awready) || (wvalid && wready)) s_state <= SWr;
                    end
                end
            end
            SRdDly: if (s_dly != 0) s_dly--; else begin
                int kind; kind = s_id[3] ? (s_addr[2] ? 1 : 0) : 2;
                rvalid <= 1; rid <= s_id; rlast <= s_beat == s_len;
                rresp <= !s_err ? 2'b00 : s_ty == 0 ? 2'b10 : s_ty == 1 ? 2'b11 : 2'b01;
                // Negative test (+rlast0_kind=K +rlast0_at=N): the N-th read response of kind K (0: I first word,
                // 1: I second word, 2: D read) carries RLAST=0 with RRESP=OKAY, a protocol violation for LEN=0.
                if (kind == rlast0_kind && ++rd_seen[kind] == rlast0_at) begin
                    rlast <= 0; rresp <= 2'b00;
                    $display("RLAST0_INJECT kind=%0d rid=%h addr=%h t=%0d", kind, s_id, s_addr, $time);
                end
                rdata <= s_err ? (32'hDEAD0000 | (nx(r_junk) & 16'hffff)) : sm_rd(s_addr + 4 * s_beat);
                s_state <= SRResp;
            end
            SRResp: if (rready) begin
                rvalid <= 0;
                if (!s_id[3]) begin tr(cyc); tr(rresp); tr(rdata); end
                if (s_beat != s_len) begin
                    s_beat++; s_err = burst_err[s_beat]; s_ty = nx(r_inj) % 3; s_dly = nx(r_rd) % 3; s_state <= SRDly2;
                end else s_state <= SIdle;
            end
            SRDly2: if (s_dly != 0) s_dly--; else begin
                rvalid <= 1; rid <= s_id; rlast <= s_beat == s_len;
                rresp <= !s_err ? 2'b00 : s_ty == 0 ? 2'b10 : s_ty == 1 ? 2'b11 : 2'b01;
                rdata <= s_err ? (32'hDEAD0000 | (nx(r_junk) & 16'hffff)) : sm_rd(s_addr + 4 * s_beat);
                s_state <= SRResp;
            end
            SWrDly: if (s_dly != 0) s_dly--; else begin
                if (!s_err) smem[{s_addr[31:2], 2'b0}] = merge(sm_rd({s_addr[31:2], 2'b0}), s_wdata, s_strb);
                bvalid <= 1; bid <= s_id; bresp <= !s_err ? 2'b00 : s_ty == 0 ? 2'b10 : s_ty == 1 ? 2'b11 : 2'b01;
                s_state <= SBResp;
            end
            SBResp: if (bready) begin bvalid <= 0; s_state <= SIdle; tr(cyc); tr(bresp); end
        endcase
    end
    // ---------------- fairness (A-FAIR), measured on sampled signals only ----------------
    // I waits from its DDR request handshake to its first AXI read; D waits from VALID to handshake.
    // Count the other side's grants (D: AR/AW handshake; I: first read of a pair) inside each wait.
    wire ax_d_req = (arvalid && arready && !arid[3]) || (awvalid && awready);
    wire ax_i_first = arvalid && arready && arid[3] && araddr[2] == 0;
    // Tie rule (section 2.3): with I in its first-read wait (from the cycle after its request handshake) and D VALID
    // in the same cycle, the grant must go to the side not granted last. Cycle indices below are the sampled cycle.
    // last_grant: D at a D handshake (= its grant), I at the AXI read of a pair's first word (no D grant can fall
    // between an I grant and that read). The I grant cycle itself is internal; it is max(i_wait_start, free_cyc),
    // free_cyc = cycle the previous transaction's response was consumed (the master accepts from that cycle).
    logic last_grant_i = 0;
    longint i_wait_start = 0, d_wait_start = 0, free_cyc = 0;
    int fair_ties = 0;
    always @(posedge clk) if (!rst) begin
        longint decide;
        if (dm == MReq && d_valid && d_wait_start == 0) d_wait_start = cyc;
        if (i_wait && ax_i_first) begin
            if (i_wait_d + ax_d_req > max_ins_d) max_ins_d = i_wait_d + ax_d_req;
            decide = i_wait_start > free_cyc ? i_wait_start : free_cyc;
            if (dm == MReq && d_valid && d_wait_start != 0 && d_wait_start <= decide) begin
                fair_ties++;
                ck(!last_grant_i, $sformatf("A-FAIR: I granted twice while D waited (decided at %0d)", decide));
            end
            i_wait = 0; last_grant_i = 1;
        end else if (i_wait && ax_d_req) i_wait_d++;
        if (dm == MReq && d_valid) begin
            if (ax_i_first) d_wait_i++;
            if (i_wait && cyc >= i_wait_start) both_wait++;
            if (d_ready_o) begin
                if (i_wait && cyc >= i_wait_start) begin
                    fair_ties++;
                    ck(last_grant_i, "A-FAIR: D granted twice while I waited");
                end
                if (d_wait_i > max_ins_i) max_ins_i = d_wait_i;
                d_wait_i = 0; d_wait_start = 0; last_grant_i = 0;
            end
        end
        if ((d_valid_o && d_ready && !(dm_burst && dm_beat != 7)) ||
            (ui_valid_o && ui_ready && im == MWait && im_tgt == TDdr && !(im_burst && im_beat != 3))) free_cyc = cyc;
        if (Mode == 0 && im == MReq && ui_valid && ui_ready_o && im_tgt == TDdr) begin
            i_wait = 1; i_wait_d = 0; i_wait_start = cyc + 1;
        end
    end
    // ---------------- response stability (A-HOLD), router_idle consistency ----------------
    logic ui_hold = 0, d_hold = 0; logic [63:0] ui_d_prev; logic [1:0] ui_e_prev; logic ui_id_prev;
    logic [31:0] d_d_prev; logic d_e_prev; logic [2:0] d_o_prev;
    always @(posedge clk) if (!rst) begin
        if (ui_hold) ck(ui_valid_o && ui_data_o == ui_d_prev && ui_error_o == ui_e_prev && ui_id_o == ui_id_prev, "A-HOLD: I response changed");
        if (d_hold) ck(d_valid_o && d_data_o == d_d_prev && d_error_o == d_e_prev && d_owner_o == d_o_prev, "A-HOLD: D response changed");
        ui_hold <= ui_valid_o && !ui_ready; d_hold <= d_valid_o && !d_ready;
        ui_d_prev <= ui_data_o; ui_e_prev <= ui_error_o; ui_id_prev <= ui_id_o;
        d_d_prev <= d_data_o; d_e_prev <= d_error_o; d_o_prev <= d_owner_o;
        run_i = (ui_valid_o && !ui_ready) ? run_i + 1 : 0; if (run_i == 3) hold_i++;
        run_d = (d_valid_o && !d_ready) ? run_d + 1 : 0; if (run_d == 3) hold_d++;
        if (idle_o) ck(!(im == MWait && im_tgt == TDdr && Mode == 0) && dm != MWait && s_state == SIdle && !rvalid && !bvalid,
            "router_idle with an outstanding transaction");
    end
    // ---------------- run ----------------
    initial begin
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("n_i=%d", n_i));
        void'($value$plusargs("n_d=%d", n_d));
        void'($value$plusargs("rlast0_kind=%d", rlast0_kind));
        void'($value$plusargs("rlast0_at=%d", rlast0_at));
        r_cfg = 32'h1234567 ^ (seed * 32'h9E3779B9); void'(nx(r_cfg)); void'(nx(r_cfg));
        r_im = nx(r_cfg); r_dm = nx(r_cfg); r_ar = nx(r_cfg); r_aw = nx(r_cfg); r_w = nx(r_cfg); r_rd = nx(r_cfg);
        r_bd = nx(r_cfg); r_inj = nx(r_cfg); r_injd = nx(r_cfg); r_uir = nx(r_cfg); r_udr = nx(r_cfg); r_ram = nx(r_cfg);
        r_junk = nx(r_cfg);
        p_ar = pick3(r_cfg); p_aw = pick3(r_cfg); p_w = pick3(r_cfg);
        p_uir = (nx(r_cfg) & 1) ? 60 : 30; p_udr = (nx(r_cfg) & 1) ? 60 : 30;
        $display("CONFIG mode=%0d seed=%0d n_i=%0d n_d=%0d ready%%: ar=%0d aw=%0d w=%0d ui=%0d d=%0d", Mode, seed, n_i, n_d,
            p_ar, p_aw, p_w, p_uir, p_udr);
        repeat (5) @(posedge clk); rst <= 0;
        wait ((!mode_i || (im_ddr_done >= n_i && im == MGap)) && dm_done >= n_d && dm == MGap);
        repeat (50) @(posedge clk);
        ck(idle_o, "router_idle at the end");
        ck(inj_i.size() == 0 && inj_d.size() == 0, "unconsumed responses at the end");
        ck(dm_done == n_d && dm_writes >= 2000 * n_d / 5000, $sformatf("D count %0d writes %0d", dm_done, dm_writes));
        for (int o = 0; o < 8; o++) ck(cov_own[o] >= 100 * n_d / 5000, $sformatf("D owner %0d seen %0d", o, cov_own[o]));
        ck(cov_dr >= 50 * n_d / 5000 && cov_dw >= 50 * n_d / 5000, $sformatf("D errors read %0d write %0d", cov_dr, cov_dw));
        ck(hold_d >= 200 * n_d / 5000, $sformatf("D held responses %0d", hold_d));
        ck(max_ins_d <= 1 && max_ins_i <= 1, $sformatf("fairness: max inserted D %0d I %0d", max_ins_d, max_ins_i));
        if (Mode == 0) begin
            ck(im_ddr_done >= n_i, $sformatf("I DDR count %0d", im_ddr_done));
            ck(cov_iid[0] >= 100 * n_i / 5000 && cov_iid[1] >= 100 * n_i / 5000, $sformatf("I ids %0d/%0d", cov_iid[0], cov_iid[1]));
            ck(cov_first >= 50 * n_i / 5000 && cov_second >= 50 * n_i / 5000 && cov_both >= 50 * n_i / 5000, $sformatf("I error pairs first %0d second %0d both %0d", cov_first, cov_second, cov_both));
            for (int t = 0; t < 3; t++) ck(cov_ty[t] >= 50 * n_i / 5000, $sformatf("I error type %0d seen %0d", t, cov_ty[t]));
            ck(both_wait >= 1000 * n_i / 5000, $sformatf("I and D waiting together %0d", both_wait));
            ck(fair_ties >= 200 * n_i / 5000, $sformatf("A-FAIR tie decisions checked %0d", fair_ties));
            ck(hold_i >= 200 * n_i / 5000, $sformatf("I held responses %0d", hold_i));
        end
        if (Mode != 2) ck(cov_ram >= 100 * n_i / 5000 && cov_err >= 100 * n_i / 5000, $sformatf("I RAM %0d local-error %0d", cov_ram, cov_err));
        $display("SUMMARY mode=%0d seed=%0d I_ddr=%0d I_ram=%0d I_err=%0d D=%0d D_writes=%0d err_pairs(first/second/both)=%0d/%0d/%0d err_types(slv/dec/exok)=%0d/%0d/%0d D_err(r/w)=%0d/%0d both_wait=%0d fair_ties=%0d max_inserted(D_during_I/I_during_D)=%0d/%0d held(I/D)=%0d/%0d cycles=%0d",
            Mode, seed, im_ddr_done, cov_ram, cov_err, dm_done, dm_writes, cov_first, cov_second, cov_both, cov_ty[0], cov_ty[1], cov_ty[2],
            cov_dr, cov_dw, both_wait, fair_ties, max_ins_d, max_ins_i, hold_i, hold_d, cyc);
        $display("DTRACE sum=%08h n=%0d", trace, trace_n);
        if (Burst) begin
            $display("BURST_COV i_bursts=%0d d_bursts=%0d beat_errors=%0d", cov_iburst, cov_dburst, cov_burst_err);
            ck(cov_iburst >= 2000 * n_i / 5000 && cov_dburst >= 500 * n_d / 5000 && cov_burst_err >= 100 * n_i / 5000, "burst coverage");
        end
        if (errors != 0) $fatal(1, "tb_cpu_mem_router: %0d errors", errors);
        $display("V2_PASS checks=%0d", checks);
        $finish;
    end
    initial begin #2000000000; $fatal(1, "global timeout"); end
endmodule
module tb_cpu_mem_router; tb_cpu_mem_router_core #(.Mode(0)) t(); endmodule
module tb_cpu_mem_router_off; tb_cpu_mem_router_core #(.Mode(1)) t(); endmodule
module tb_cpu_mem_router_direct; tb_cpu_mem_router_core #(.Mode(2)) t(); endmodule
module tb_cpu_mem_router_burst; tb_cpu_mem_router_core #(.Mode(0), .Burst(1)) t(); endmodule
