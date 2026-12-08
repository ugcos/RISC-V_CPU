// Linux C3 CPU-level test: cpu_subsys with DdrExecEnable, IExec = DdrCache = [0xC000_0000, 0xC010_0000), and a
// behavioral AXI DDR slave. Firmware: ram-low/ram-high.hex (local RAM) + ddr.hex (one word per line from 0xC000_0000).
// Slave: single outstanding (checked), AR/AW/W READY each 1 with probability +ready=P% (seeded), R/B after
// 0..+lat cycles; 0xC000_9000-0xC000_9FFF answers SLVERR (error page); +poison0..7=addr make single words answer
// SLVERR on reads; other addresses outside the window answer DECERR; 0x8000_7FE0 is a plain OKAY register.
// Logs V2_RETIRE / V2_MEM / V2_TRAP in the tb_cpu format for compare_iss; ends 8 cycles after the store of 1 to
// tohost (0x8000_1FF0); a store of any other value fails.
// Monitors: A-COVER-1/2/3 on cache_frontend_native's sync state machine, router_idle vs. the slave, ordering
// (no AXI request while one is in flight), and counters for redirects/FENCE.I during in-flight I fills and I/D ties.
// Burst=1 (tb_cpu_ddr_burst*, BURST_DESIGN 9 T4): cpu_subsys BurstRead=1; the slave serves INCR LEN=7 line reads beat
// by beat (RLAST on the 8th, error page / poison per word, 0..lat/4 cycles between beats); line_8400_reads counts beats.
`timescale 1ns/1ps
module tb_cpu_ddr_core #(parameter bit AtomicA = 0, parameter bit Burst = 0, parameter integer DCacheBytes = 2048,
    parameter integer ICacheBytes = 16384, parameter bit BtbLutRam = 0, parameter bit IMetaLutRam = 0);
    import cpu_types_pkg::*;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int unsigned seed = 1, ready_p = 100, lat = 0;
    longint cyc = 0;
    int errors = 0;
    task automatic fail(input string m); errors++; $display("ERROR t=%0d %s", cyc, m); if (errors > 10) $fatal(1, "too many errors"); endtask
    function automatic logic [31:0] nx(ref logic [31:0] s); s ^= s << 13; s ^= s >> 17; s ^= s << 5; return s; endfunction
    logic [31:0] r_ar, r_aw, r_w, r_lat;
    // ---------------- DUT ----------------
    wire [3:0] awid, arid; wire [31:0] awaddr, araddr, wdata; wire [7:0] awlen, arlen;
    wire [2:0] awsize, arsize; wire [1:0] awburst, arburst; wire [3:0] wstrb;
    wire awvalid, wvalid, wlast, bready, arvalid, rready;
    logic [3:0] bid = 0, rid = 0; logic [1:0] bresp = 0, rresp = 0; logic bvalid = 0, rvalid = 0, rlast = 1;
    logic [31:0] rdata = 0;
    logic ar_r = 0, aw_r = 0, w_r = 0;
    typedef enum logic [2:0] {SIdle, SWr, SRdDly, SRResp, SWrDly, SBResp} sstate_t;
    sstate_t s_state = SIdle;
    logic aw_done = 0, w_done = 0;
    wire arready = s_state == SIdle && ar_r;
    wire awready = (s_state == SIdle || s_state == SWr) && !aw_done && aw_r;
    wire wready = (s_state == SIdle || s_state == SWr) && !w_done && w_r;
    wire quiescent, drained, trapped; wire [31:0] trap_cause;
    retirement_t retired [2];
    cpu_subsys #(.InitLow("ram-low.hex"), .InitHigh("ram-high.hex"), .CACHE_ENABLE(1), .DdrExecEnable(1),
        .IExecBase(32'hC0000000), .IExecLimit(32'hC0100000), .DdrCacheBase(32'hC0000000), .DdrCacheLimit(32'hC0100000),
        .AtomicA(AtomicA), .BurstRead(Burst), .DCacheBytes(DCacheBytes), .ICacheBytes(ICacheBytes), .BtbLutRam(BtbLutRam), .IMetaLutRam(IMetaLutRam)) u_dut (
        .clk_i(clk), .rst_i(rst), .quiesce_i(1'b0), .irq_external_i(1'b0),
        .irq_software_i(1'b0), .irq_timer_i(1'b0), .time_i(64'd0),
        .quiescent_o(quiescent), .cache_drained_o(drained), .trap_o(trapped), .trap_cause_o(trap_cause), .retire_o(retired),
        .m_awid(awid), .m_awaddr(awaddr), .m_awlen(awlen), .m_awsize(awsize), .m_awburst(awburst),
        .m_awvalid(awvalid), .m_awready(awready), .m_wdata(wdata), .m_wstrb(wstrb), .m_wlast(wlast),
        .m_wvalid(wvalid), .m_wready(wready), .m_bid(bid), .m_bresp(bresp), .m_bvalid(bvalid), .m_bready(bready),
        .m_arid(arid), .m_araddr(araddr), .m_arlen(arlen), .m_arsize(arsize), .m_arburst(arburst),
        .m_arvalid(arvalid), .m_arready(arready), .m_rid(rid), .m_rdata(rdata), .m_rresp(rresp),
        .m_rlast(Burst ? rlast : 1'b1), .m_rvalid(rvalid), .m_rready(rready));
    // ---------------- AXI DDR slave ----------------
    logic [31:0] ddr [0:262143];
    logic [31:0] poison [8];
    logic [31:0] reg_7fe0 = 0;
    function automatic logic [1:0] resp_of(input logic [31:0] a, input bit rd);
        if (a >= 32'hC0009000 && a < 32'hC000A000) return 2'b10;
        if (a >= 32'hC0000000 && a < 32'hC0100000) begin
            if (rd) for (int k = 0; k < 8; k++) if ({a[31:2], 2'b0} == poison[k]) return 2'b10;
            return 2'b00;
        end
        if ({a[31:2], 2'b0} == 32'h80007fe0) return 2'b00;
        return 2'b11;
    endfunction
    int s_dly; logic [31:0] s_addr, s_wdata; logic [3:0] s_strb, s_id;
    int s_len = 0, s_beat = 0;
    longint ax_i = 0, ax_d = 0, ax_dw = 0, line_c400 = 0, burst_i = 0, burst_d = 0;
    always @(posedge clk) if (!rst) begin
        ar_r <= (nx(r_ar) % 100) < ready_p; aw_r <= (nx(r_aw) % 100) < ready_p; w_r <= (nx(r_w) % 100) < ready_p;
        if (s_state != SIdle && s_state != SWr && (arvalid || awvalid || wvalid)) fail("AXI request while a transaction is in flight");
        if (s_state == SWr && (arvalid || (awvalid && aw_done) || (wvalid && w_done))) fail("AXI extra request during a write");
        case (s_state)
            SIdle, SWr: begin
                if (arvalid && arready) begin
                    if (!(arlen == 0 || (Burst && arlen == 7 && araddr[4:0] == 0 && araddr >= 32'hC0000000 && araddr < 32'hC0100000))
                        || arsize != 2 || arburst != 1) fail("AR attributes");
                    s_addr = araddr; s_id = arid; s_dly = lat ? nx(r_lat) % (lat + 1) : 0; s_state <= SRdDly;
                    s_len = arlen; s_beat = 0;
                    if (arlen == 7) begin if (arid[3]) burst_i++; else burst_d++; end
                    if (arid[3]) ax_i++; else ax_d++;
                    if (!Burst && arid[3] && araddr >= 32'hC0008400 && araddr < 32'hC0008420) line_c400++;   // ddr_poison case e
                end else begin
                    if (awvalid && awready) begin s_addr = awaddr; s_id = awid; if (awid[3]) fail("I-side write"); end
                    if (wvalid && wready) begin s_wdata = wdata; s_strb = wstrb; end
                    if ((aw_done || (awvalid && awready)) && (w_done || (wvalid && wready))) begin
                        s_dly = lat ? nx(r_lat) % (lat + 1) : 0; s_state <= SWrDly; aw_done <= 0; w_done <= 0; ax_dw++;
                    end else begin
                        if (awvalid && awready) aw_done <= 1;
                        if (wvalid && wready) w_done <= 1;
                        if ((awvalid && awready) || (wvalid && wready)) s_state <= SWr;
                    end
                end
            end
            SRdDly: if (s_dly != 0) s_dly--; else begin
                logic [31:0] a; a = s_addr + 4 * s_beat;
                rvalid <= 1; rid <= s_id; rresp <= resp_of(a, 1); rlast <= s_beat == s_len;
                rdata <= resp_of(a, 1) != 0 ? 32'hDEADBEEF :
                         ({a[31:2], 2'b0} == 32'h80007fe0) ? reg_7fe0 : ddr[a[19:2]];
                if (Burst && s_id[3] && a >= 32'hC0008400 && a < 32'hC0008420) line_c400++;   // ddr_poison case e (beats)
                s_state <= SRResp;
            end
            SRResp: if (rready) begin
                rvalid <= 0;
                if (s_beat != s_len) begin s_beat++; s_dly = lat ? nx(r_lat) % (lat / 4 + 1) : 0; s_state <= SRdDly; end
                else s_state <= SIdle;
            end
            SWrDly: if (s_dly != 0) s_dly--; else begin
                bresp <= resp_of(s_addr, 0); bid <= s_id; bvalid <= 1;
                if (resp_of(s_addr, 0) == 0) begin
                    if ({s_addr[31:2], 2'b0} == 32'h80007fe0) reg_7fe0 <= s_wdata;
                    else for (int b = 0; b < 4; b++) if (s_strb[b]) ddr[s_addr[19:2]][8*b +: 8] = s_wdata[8*b +: 8];
                end
                s_state <= SBResp;
            end
            SBResp: if (bready) begin bvalid <= 0; s_state <= SIdle; end
        endcase
    end
    // ---------------- retirement log (tb_cpu format) and end of test ----------------
    longint expected_order = 0, checks = 0, traps = 0;
    int signature = 0, finish_delay = 0;
    always @(posedge clk) if (!rst) begin
        for (int n = 0; n < 2; n++) if (retired[n].valid) begin
            if (retired[n].order !== expected_order) $fatal(1, "retirement order/duplicate");
            expected_order++;
            $display("V2_RETIRE %0d %08h %08h %0d %08h %08h", retired[n].order, retired[n].pc, retired[n].insn, retired[n].rd,
                     retired[n].value, retired[n].next_pc);
            if (retired[n].mem_rmask != 0 || retired[n].mem_wmask != 0)
                $display("V2_MEM %0d %08h %h %h %08h %08h", retired[n].order, retired[n].mem_addr,
                         retired[n].mem_rmask, retired[n].mem_wmask, retired[n].mem_rdata, retired[n].mem_wdata);
            if (retired[n].mem_wmask != 0 && retired[n].mem_addr == 32'h80001ff0) begin
                if (signature != 0 || retired[n].mem_wdata != 1) $fatal(1, "program signature %h", retired[n].mem_wdata);
                signature = 1;
            end
            checks++;
        end
        if (trapped) begin
            $display("V2_TRAP %08h %08h %08h", u_dut.u_cpu.trap_pc_o, trap_cause, u_dut.u_cpu.trap_tval_o); traps++;
        end
    end
    // ---------------- monitors ----------------
    wire [1:0] sync_state = u_dut.u_cache.u_native.gen_cache.state_q;   // Run, Drain, Maintain, Finish
    logic [1:0] sync_prev = 0; logic cover3_q = 0;
    longint idle_decisive = 0, redirect_fill = 0, fence_fill = 0, ties = 0, syncs = 0, max_i_lat = 0, i_lat = 0, ddr_i_fills = 0;
    always @(posedge clk) if (!rst) begin
        // A-COVER-1: Maintain/Finish -> router idle, no backend request, no AXI request
        if ((sync_state == 2 || sync_state == 3) &&
            (!u_dut.router_idle || u_dut.biv || u_dut.bdv || arvalid || awvalid || wvalid || rvalid || bvalid))
            fail("A-COVER-1: activity during Maintain/Finish");
        // A-COVER-2: no new upstream acceptance outside Run
        if (sync_state != 0 && (u_dut.u_cache.u_native.i_ready_o || u_dut.u_cache.u_native.d_ready_o))
            fail("A-COVER-2: request accepted outside Run");
        // A-COVER-3: Drain->Maintain only with ic_idle && dc_idle && ram_sync && router_idle (sampled last cycle)
        if (sync_prev == 1 && sync_state == 2 && !cover3_q) fail("A-COVER-3: Drain->Maintain without full idle");
        cover3_q <= u_dut.u_cache.u_native.gen_cache.ic_idle && u_dut.u_cache.u_native.gen_cache.dc_idle &&
                    u_dut.ram_sync && u_dut.router_idle;
        if (sync_prev == 0 && sync_state == 1) syncs++;
        // router_idle as the deciding term: Drain cycles where every other Drain->Maintain condition holds
        if (sync_state == 1 && u_dut.u_cache.u_native.gen_cache.ic_idle && u_dut.u_cache.u_native.gen_cache.dc_idle &&
            u_dut.ram_sync && !u_dut.router_idle) idle_decisive++;
        sync_prev <= sync_state;
        // router_idle must imply an idle slave
        if (u_dut.router_idle && (s_state != SIdle || rvalid || bvalid)) fail("router_idle with an AXI transaction in flight");
        // lifecycle observations
        if (u_dut.u_cpu.flush_q && u_dut.u_router.i_state != 0) redirect_fill++;
        if (u_dut.u_cpu.fence_start && u_dut.u_router.i_state != 0) fence_fill++;
        if ((u_dut.u_router.i_state == 1 || (Burst && u_dut.u_router.i_state == 6)) && u_dut.u_router.d_valid_i) ties++;
        if (u_dut.u_router.i_state != 0) i_lat++; else begin if (i_lat > max_i_lat) max_i_lat = i_lat; i_lat = 0; end
        if (u_dut.u_router.ui_valid_i && u_dut.u_router.ui_ready_o && u_dut.u_router.to_ddr) ddr_i_fills++;
        if (i_lat > 5000) fail("I DDR request outstanding for more than 5000 cycles");
        if (signature != 0) begin
            finish_delay++;
            if (finish_delay == 8) begin
                if (errors) $fatal(1, "tb_cpu_ddr: %0d errors", errors);
                $display("V2_C3 retired=%0d traps=%0d syncs=%0d ddr_fetch_requests=%0d axi_i_reads=%0d axi_d_reads=%0d axi_d_writes=%0d redirect_during_fill=%0d fence_during_fill=%0d id_ties=%0d max_i_latency=%0d line_8400_reads=%0d router_idle_decisive=%0d cycles=%0d",
                         checks, traps, syncs, ddr_i_fills, ax_i, ax_d, ax_dw, redirect_fill, fence_fill, ties, max_i_lat, line_c400, idle_decisive, cyc);
                if (Burst) $display("V2_BURST axi_i_bursts=%0d axi_d_bursts=%0d", burst_i, burst_d);
                $display("V2_PASS checks=%0d", checks);
                $finish;
            end
        end
    end
    always @(posedge clk) cyc <= cyc + 1;
    initial begin
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("ready=%d", ready_p));
        void'($value$plusargs("lat=%d", lat));
        for (int k = 0; k < 8; k++) begin
            string n; poison[k] = 32'hffffffff; n = $sformatf("poison%0d=%%h", k); void'($value$plusargs(n, poison[k]));
        end
        r_ar = 32'h1234567 ^ (seed * 32'h9E3779B9); void'(nx(r_ar)); r_aw = nx(r_ar); r_w = nx(r_ar); r_lat = nx(r_ar);
        for (int k = 0; k < 262144; k++) ddr[k] = 0;
        $readmemh("ddr.hex", ddr);
        $display("CONFIG AtomicA=%0d seed=%0d ready=%0d%% lat=0..%0d", AtomicA, seed, ready_p, lat);
        repeat (5) @(posedge clk); rst <= 0;
    end
    initial begin #400000000; $fatal(1, "timeout"); end
    // +dtest_wrongway (run_cpu_ddr.py dways_wrong): TB-only mutation of the T078 board fault - a way-0 D-cache read
    // returns the way-1 word of the same row; tb/linux/ddr_dcache_ways.S must then end with tohost = 3.
    initial if ($test$plusargs("dtest_wrongway"))
        force u_dut.u_cache.u_native.gen_cache.u_dcache.read0_q = u_dut.u_cache.u_native.gen_cache.u_dcache.read1_q;
endmodule
module tb_cpu_ddr; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0)) t(); endmodule
module tb_cpu_ddr_atomic; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1)) t(); endmodule
module tb_cpu_ddr_burst; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1)) t(); endmodule
module tb_cpu_ddr_burst_d4k; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1), .DCacheBytes(4096)) t(); endmodule
module tb_cpu_ddr_atomic_burst_d4k; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1), .DCacheBytes(4096)) t(); endmodule
module tb_cpu_ddr_burst_d4k_i32k; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768)) t(); endmodule
module tb_cpu_ddr_atomic_burst_d4k_i32k; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768)) t(); endmodule
module tb_cpu_ddr_atomic_burst; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1)) t(); endmodule
module tb_cpu_ddr_burst_d4k_i32k_btblr; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1)) t(); endmodule
module tb_cpu_ddr_burst_d4k_i32k_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .IMetaLutRam(1)) t(); endmodule
module tb_cpu_ddr_burst_d4k_i32k_btblr_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(0), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1), .IMetaLutRam(1)) t(); endmodule
module tb_cpu_ddr_atomic_burst_d4k_i32k_btblr; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1)) t(); endmodule
module tb_cpu_ddr_atomic_burst_d4k_i32k_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .IMetaLutRam(1)) t(); endmodule
module tb_cpu_ddr_atomic_burst_d4k_i32k_btblr_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_cpu_ddr_core #(.AtomicA(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1), .IMetaLutRam(1)) t(); endmodule
