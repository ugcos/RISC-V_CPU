// BURST_DESIGN 4.3.2 directed test of soc_cpu_axi_master with BurstRead=1 (T2): every row of the master table.
// Native driver: one request at a time (single read, write or line burst), random response READY. AXI slave:
// random AR/AW/W READY, R/B after 0-12 cycles, burst beats with random gaps, per-transaction injection:
// RRESP error on a random beat, RLAST on beat k<7 (early, the slave stops there) or no RLAST on beat 7 (missing).
// The master's RLAST assertion is switched off with +axim_no_rlast_check, except in the fail-stop runs
// (+rlast_fatal=1: the first injected anomaly must stop the simulation with AXIM_RID_OR_RLAST).
// +rst_pad=1: R3, a CPU reset while the master pads (R_PAD); afterwards idle_o=1 and the next request works.
// Plusargs: seed=, n= (requests). Prints AXIM_COV and V2_PASS.
`timescale 1ns/1ps
module tb_axim_burst;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int unsigned seed = 1, n = 4000;
    int rlast_fatal = 0, rst_pad = 0, errors = 0;
    longint cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    task automatic fail(input string m); errors++; $display("ERROR t=%0d %s", cyc, m); if (errors > 20) $fatal(1, "too many errors"); endtask
    function automatic logic [31:0] mem(input logic [31:0] a); return ({a[31:2], 2'b0} * 32'h9E3779B1) ^ 32'h0BAD5EED; endfunction
    // ---------------- DUT ----------------
    logic n_valid = 0, n_write = 0, n_burst = 0, n_ready = 0;
    logic [31:0] n_addr = 0, n_wdata = 0; logic [3:0] n_mask = 0; logic [2:0] n_owner = 0;
    wire n_ready_o, n_valid_o, n_error_o, n_last_o, idle_o; wire [31:0] n_data_o; wire [2:0] n_owner_o;
    wire [3:0] awid, arid; wire [31:0] awaddr, araddr, wdata; wire [7:0] awlen, arlen;
    wire [2:0] awsize, arsize; wire [1:0] awburst, arburst; wire [3:0] wstrb;
    wire awvalid, wvalid, wlast, bready, arvalid, rready;
    logic arready = 0, awready = 0, wready = 0, bvalid = 0, rvalid = 0, rlast = 0;
    logic [3:0] bid = 0, rid = 0; logic [1:0] bresp = 0, rresp = 0; logic [31:0] rdata = 0;
    soc_cpu_axi_master #(.BurstRead(1)) dut (.clk_i(clk), .rst_i(rst),
        .n_valid_i(n_valid), .n_ready_o(n_ready_o), .n_addr_i(n_addr), .n_data_i(n_wdata), .n_write_i(n_write),
        .n_mask_i(n_mask), .n_owner_i(n_owner), .n_src_i(1'b0), .n_burst_i(n_burst), .n_src_o(), .n_last_o(n_last_o),
        .idle_o(idle_o), .n_valid_o(n_valid_o), .n_ready_i(n_ready), .n_data_o(n_data_o), .n_error_o(n_error_o),
        .n_owner_o(n_owner_o),
        .m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awsize(awsize), .m_awburst(awburst),
        .m_awvalid(awvalid), .m_awready(awready), .m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast),
        .m_wvalid(wvalid), .m_wready(wready), .m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
        .m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arsize(arsize), .m_arburst(arburst),
        .m_arvalid(arvalid), .m_arready(arready), .m_rid(rid), .m_rdata(rdata), .m_rresp(rresp),
        .m_rlast(rlast), .m_rvalid(rvalid), .m_rready(rready));
    // ---------------- AXI slave ----------------
    // injection of the current read: inj_kind 0 none, 1 early RLAST on beat inj_k (0..6), 2 missing RLAST on beat 7;
    // err_beat: beat with RRESP=SLVERR (-1 none)
    int inj_kind = 0, inj_k = 0, err_beat = -1;
    int cov_early [7], cov_missing = 0, cov_err_beat = 0;
    always @(posedge clk) begin
        if (rst) begin arready <= 0; awready <= 0; wready <= 0; end
        else begin arready <= $urandom % 3 != 0; awready <= $urandom % 2; wready <= $urandom % 2; end
    end
    initial begin : slave
        forever begin
            @(posedge clk);
            if (rst) begin rvalid <= 0; bvalid <= 0; rlast <= 0; continue; end
            if (arvalid && arready) begin
                logic [31:0] a; logic [3:0] id; int len;
                a = araddr; id = arid; len = arlen;
                if (!(arsize == 2 && arburst == 1 && (len == 0 || (len == 7 && a[4:0] == 0)))) fail("AR shape");
                repeat ($urandom % 13) @(posedge clk);
                for (int b = 0; b <= len; b++) begin
                    bit early, last;
                    early = len == 7 && inj_kind == 1 && b == inj_k;
                    last = early || (b == len && !(len == 7 && inj_kind == 2));
                    rvalid <= 1; rid <= id; rdata <= mem(a + 4 * b); rlast <= last;
                    rresp <= (b == err_beat) ? 2'b10 : 2'b00;
                    do @(posedge clk); while (!rready && !rst);
                    if (rst) break;
                    rvalid <= 0; rlast <= 0;
                    if (early) break;
                    if (b != len) repeat ($urandom % 3) @(posedge clk);
                end
                rvalid <= 0; rlast <= 0;
            end else if (awvalid && awready) begin
                logic [3:0] id; id = awid;
                if (!(awlen == 0 && awsize == 2 && awburst == 1)) fail("AW shape");
                while (!bready) begin @(posedge clk); if (rst) break; end      // AW and W both done (W may precede AW)
                if (rst) continue;
                repeat ($urandom % 13) @(posedge clk);
                bvalid <= 1; bid <= id; bresp <= ($urandom % 10 == 0) ? 2'b10 : 2'b00;
                do @(posedge clk); while (!bready && !rst);
                bvalid <= 0;
            end
        end
    end
    // ---------------- coverage of the master table ----------------
    int cov_m0 = 0, cov_r0 = 0, cov_w0 = 0, cov_m2 = 0, cov_m3 = 0, cov_m4 = 0, cov_m5 = 0, cov_m6 = 0, cov_e1m3 = 0;
    int cov_pad_bp = 0, cov_r1 = 0, cov_w2 = 0, cov_rst_pad = 0, cov_burst_bp = 0;
    always @(posedge clk) if (!rst) begin
        if (n_valid && n_ready_o) begin
            if (n_write) cov_w0++; else if (n_burst) cov_m0++; else cov_r0++;
        end
        if (rvalid && rready && !dut.burst_q) cov_r1++;
        if (bvalid && bready) cov_w2++;
        if (rvalid && rready && dut.burst_q) begin
            if (dut.cnt_q == 7) cov_m2++;
            else if (rlast) cov_m4++;
            else begin cov_m3++; if (n_valid_o && n_ready) cov_e1m3++; end
        end
        if (dut.burst_q && !dut.pad_q && rvalid && !rready) cov_burst_bp++;
        if (dut.pad_q) begin
            if (n_valid_o && !n_ready) cov_pad_bp++;
            else if (dut.cnt_q == 7) cov_m6++; else cov_m5++;
        end
    end
    // ---------------- driver + scoreboard ----------------
    task automatic take(output logic [31:0] d, output logic e, output logic l, output logic [2:0] o);
        do begin
            @(negedge clk); n_ready = $urandom % 4 != 0;
            @(posedge clk);
        end while (!(n_valid_o && n_ready) && !rst);
        d = n_data_o; e = n_error_o; l = n_last_o; o = n_owner_o;
        @(negedge clk); n_ready = 0;
    endtask
    task automatic chk(input bit c, input string m); if (!c) fail(m); endtask
    task automatic one(input int i);
        logic [31:0] a, d; logic e, l; logic [2:0] o, own; int kind, v;
        kind = $urandom % 10;          // 0-1 write, 2-3 single read, 4-9 burst
        own = $urandom;
        a = 32'hC000_0000 + (($urandom % 4096) << 2);
        inj_kind = 0; err_beat = -1;
        if (kind >= 4) begin
            a[4:0] = 0;
            v = $urandom % 100;
            if (v < 12) begin inj_kind = 1; inj_k = $urandom % 7; cov_early[inj_k]++; end
            else if (v < 18) begin inj_kind = 2; cov_missing++; end
            if ($urandom % 8 == 0) begin err_beat = $urandom % 8; cov_err_beat++; end
        end else if (kind >= 2 && $urandom % 10 == 0) err_beat = 0;
        @(negedge clk);
        n_valid = 1; n_addr = a; n_write = kind < 2; n_burst = kind >= 4; n_owner = own;
        n_wdata = $urandom; n_mask = 4'hf;
        do @(posedge clk); while (!n_ready_o);
        @(negedge clk); n_valid = 0; n_burst = 0;
        if (kind < 2) begin
            take(d, e, l, o);
            if (rst) return;
            chk(l && o == own && d == 0, $sformatf("write response d=%h l=%b o=%0d", d, l, o));
        end else if (kind < 4) begin
            take(d, e, l, o);
            if (rst) return;
            chk(l && o == own && e == (err_beat == 0) && d == mem(a), $sformatf("single read d=%h e=%b l=%b", d, e, l));
        end else begin
            for (int b = 0; b < 8; b++) begin
                bit xe; logic [31:0] xd;
                // expected: early RLAST at k -> beat k error with bus data, beats after k padded (0, error);
                // missing RLAST -> beat 7 error
                xd = (inj_kind == 1 && b > inj_k) ? 32'd0 : mem(a + 4 * b);
                xe = (b == err_beat && !(inj_kind == 1 && b > inj_k)) || (inj_kind == 1 && b >= inj_k) ||
                     (inj_kind == 2 && b == 7);
                take(d, e, l, o);
                if (rst) return;
                chk(o == own && l == (b == 7) && e == xe && d == xd,
                    $sformatf("burst a=%h beat %0d d=%h/%h e=%b/%b l=%b inj=%0d/%0d err_beat=%0d", a, b, d, xd, e, xe, l, inj_kind, inj_k, err_beat));
            end
        end
    endtask
    // R3: reset while padding; the next request must start from a clean master
    initial begin : r3
        forever begin
            @(posedge clk);
            if (rst_pad && !rst && dut.pad_q && $urandom % 2) begin
                @(negedge clk); rst = 1; cov_rst_pad++;
                repeat (2) @(posedge clk);
                @(negedge clk); rst = 0;
                @(posedge clk);
                chk(idle_o && !rvalid, "R3: master not idle after reset in R_PAD");
            end
        end
    end
    initial begin
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("n=%d", n));
        void'($value$plusargs("rlast_fatal=%d", rlast_fatal));
        void'($value$plusargs("rst_pad=%d", rst_pad));
        void'($urandom(seed));
        repeat (5) @(posedge clk); rst = 0;
        for (int i = 0; i < n; i++) begin
            one(i);
            if (rst) begin wait (!rst); @(negedge clk); n_valid = 0; n_burst = 0; n_ready = 0; end
        end
        repeat (20) @(posedge clk);
        chk(idle_o, "idle at the end");
        $display("AXIM_COV W0=%0d R0=%0d M0=%0d R1=%0d W2=%0d M2=%0d M3=%0d E1+M3=%0d M4=%0d M5=%0d M6=%0d pad_backpressure=%0d burst_backpressure=%0d early=%0d/%0d/%0d/%0d/%0d/%0d/%0d missing=%0d err_beat=%0d rst_in_pad=%0d",
            cov_w0, cov_r0, cov_m0, cov_r1, cov_w2, cov_m2, cov_m3, cov_e1m3, cov_m4, cov_m5, cov_m6, cov_pad_bp, cov_burst_bp,
            cov_early[0], cov_early[1], cov_early[2], cov_early[3], cov_early[4], cov_early[5], cov_early[6], cov_missing, cov_err_beat, cov_rst_pad);
        chk(cov_w0 > 0 && cov_r0 > 0 && cov_m0 > 0 && cov_r1 > 0 && cov_w2 > 0 && cov_m2 > 0 && cov_m3 > 0 && cov_e1m3 > 0 &&
            cov_m4 > 0 && cov_m5 > 0 && cov_m6 > 0 && cov_pad_bp > 0 && cov_burst_bp > 0 && cov_missing > 0 && cov_err_beat > 0,
            "coverage hole");
        for (int k = 0; k < 7; k++) chk(cov_early[k] > 0, $sformatf("early RLAST at beat %0d not covered", k));
        if (rst_pad) chk(cov_rst_pad > 0, "R3 not covered");
        if (errors != 0) $fatal(1, "tb_axim_burst: %0d errors", errors);
        $display("V2_PASS checks=%0d", n);
        $finish;
    end
    initial begin #200ms; $fatal(1, "global timeout"); end
endmodule
