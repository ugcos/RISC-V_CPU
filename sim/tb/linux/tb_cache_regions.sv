// Linux C2 unit test: cache_frontend_native second executable / D-cacheable windows (IExec*, DdrCache*).
// Mode 0: windows on, IExec = DdrCache = [0xC000_0000, 0xC001_0000), Uncached carve-out [0xC000_4000, 0xC000_4020).
// Mode 1: all new parameters at their defaults (off): DDR fetches are rejected, DDR data is uncached.
// Checks: (a) the same operation sequence (miss, hits, write-through, other line, error beat) gives identical
// backend transaction counts, data and error bits in RAM and in the DDR window; (b) boundary addresses
// (base-8/-4, base, limit-8/-4, limit) are classified per the [Base, Limit) contract; (c) the Uncached window
// carves lines out of the DDR window; (d) DDR writes stay blocking write-through (never posted).
// Bad-parameter tops must stop at time 0 with the named C2_* fatal (run by scripts/run_cache_regions.py).
// Burst=1 (tb_cache_regions_burst, BURST_DESIGN 2, 9 T3): BurstRead=1. The backend answers a request marked
// md_burst_o / mi_burst_o with all beats of the line in order; counts below are beats, so (a) still compares RAM
// (one request per beat) with the DDR window (one burst per fill); every DDR fill must be exactly one burst.
`timescale 1ns/1ps
module tb_cache_regions_core #(
    parameter int Mode = 0,
    parameter bit Burst = 0,
    parameter logic [31:0] IExecBase = 32'hC0000000, IExecLimit = 32'hC0010000,
    parameter logic [31:0] DdrCacheBase = 32'hC0000000, DdrCacheLimit = 32'hC0010000
);
    localparam logic [31:0] RamBase = 32'h80000000, RamLimit = 32'h80007fe0;
    localparam logic [31:0] UncBase = 32'hC0004000, UncLimit = 32'hC0004020;
    logic clk = 0; always #5 clk = ~clk;
    logic rst = 1;
    int errors = 0; longint checks = 0;
    task automatic ck(input bit c, input string m); checks++; if (!c) begin errors++; $display("ERROR %s", m); end endtask
    function automatic logic [31:0] f(input logic [31:0] a); return ({a[31:2], 2'b0} * 32'h9E3779B1) ^ 32'hA5A50F0F; endfunction
    logic [31:0] mem [logic [31:0]];
    function automatic logic [31:0] rd(input logic [31:0] a); return mem.exists({a[31:2], 2'b0}) ? mem[{a[31:2], 2'b0}] : f(a); endfunction
    logic [31:0] err_word = 32'hffffffff;      // backend answers this word with an error
    // CPU side
    logic i_valid = 0, i_id = 0, d_valid = 0, d_write = 0;
    logic [31:0] i_addr = 0, d_addr = 0, d_data = 0; logic [3:0] d_mask = 0; logic [2:0] d_owner = 0;
    wire i_ready_o, i_valid_o, i_id_o, d_ready_o, d_valid_o, d_error_o, posted;
    wire [63:0] i_data_o; wire [1:0] i_error_o; wire [31:0] d_data_o; wire [2:0] d_owner_o;
    // backends
    wire mi_valid_o, mi_id_o, md_valid_o, md_write_o, mi_ready_o, md_ready_o, sync_o, mem_sync_o, mi_burst_o, md_burst_o;
    wire [31:0] mi_addr_o, md_addr_o, md_data_o; wire [3:0] md_mask_o; wire [2:0] md_owner_o;
    logic mi_valid = 0, mi_id = 0, md_valid = 0, md_err = 0; logic [63:0] mi_data = 0; logic [1:0] mi_err = 0;
    logic [31:0] md_data = 0; logic [2:0] md_owner = 0;
    cache_frontend_native #(.CACHE_ENABLE(1), .IBytes(16384), .DBytes(2048), .RamBase(RamBase), .RamLimit(RamLimit),
        .UncachedBase(Mode == 0 ? UncBase : 32'h0), .UncachedLimit(Mode == 0 ? UncLimit : 32'h0),
        .IExecBase(Mode == 0 ? IExecBase : 32'h0), .IExecLimit(Mode == 0 ? IExecLimit : 32'h0),
        .DdrCacheBase(Mode == 0 ? DdrCacheBase : 32'h0), .DdrCacheLimit(Mode == 0 ? DdrCacheLimit : 32'h0),
        .PostedWriteHit(1), .ClassifyBypass(0), .BurstRead(Burst)) dut (
        .clk_i(clk), .rst_i(rst),
        .i_valid_i(i_valid), .i_ready_o(i_ready_o), .i_addr_i(i_addr), .i_id_i(i_id),
        .i_valid_o(i_valid_o), .i_ready_i(1'b1), .i_data_o(i_data_o), .i_error_o(i_error_o), .i_id_o(i_id_o),
        .d_valid_i(d_valid), .d_ready_o(d_ready_o), .d_addr_i(d_addr), .d_data_i(d_data), .d_write_i(d_write),
        .d_mask_i(d_mask), .d_size_i(2'd2), .d_owner_i(d_owner),
        .d_valid_o(d_valid_o), .d_ready_i(1'b1), .d_data_o(d_data_o), .d_error_o(d_error_o), .d_owner_o(d_owner_o),
        .sync_i(1'b0), .sync_o(sync_o),
        .mi_valid_o(mi_valid_o), .mi_ready_i(1'b1), .mi_addr_o(mi_addr_o), .mi_id_o(mi_id_o), .mi_burst_o(mi_burst_o),
        .mi_valid_i(mi_valid), .mi_ready_o(mi_ready_o), .mi_data_i(mi_data), .mi_error_i(mi_err), .mi_id_i(mi_id),
        .md_valid_o(md_valid_o), .md_ready_i(1'b1), .md_addr_o(md_addr_o), .md_data_o(md_data_o), .md_write_o(md_write_o),
        .md_mask_o(md_mask_o), .md_owner_o(md_owner_o), .md_burst_o(md_burst_o),
        .md_valid_i(md_valid), .md_ready_o(md_ready_o), .md_data_i(md_data), .md_error_i(md_err), .md_owner_i(md_owner),
        .mem_sync_o(mem_sync_o), .mem_sync_i(1'b1),
        // d_drain_i=0: these are CPU requests, not store-buffer drains, so no write may be posted
        .d_drain_i(1'b0), .posted_pending_o(posted), .c_empty_i(1'b1),
        .c_addr_i(d_addr), .c_write_i(d_write), .c_size_i(2'd2), .c_mask_i(d_mask));
    // backend models: one cycle latency, count handshakes
    int n_mi = 0, n_md_r = 0, n_md_w = 0, n_mi_b = 0, n_md_b = 0;
    int mi_left = 0, md_left = 0; logic [31:0] mi_next, md_next; logic mi_bid; logic [2:0] md_bown;
    always @(posedge clk) begin
        if (mi_valid && mi_ready_o) mi_valid <= 0;
        if (mi_valid_o && Burst && mi_burst_o) begin
            // line burst: 4 beats follow, one per cycle while the cache takes them
            ck(mi_addr_o[4:0] == 0 && mi_left == 0 && mi_addr_o >= IExecBase && mi_addr_o < IExecLimit, "I burst request");
            n_mi_b++; mi_left = 4; mi_next = mi_addr_o; mi_bid = mi_id_o;
        end else if (mi_valid_o) begin   // mi_ready_i = 1
            ck(mi_left == 0, "I request during a burst");
            n_mi++; mi_valid <= 1; mi_id <= mi_id_o;
            mi_data <= {rd(mi_addr_o + 4), rd(mi_addr_o)};
            mi_err <= {mi_addr_o + 4 == err_word, mi_addr_o == err_word};
        end
        if (mi_left != 0 && !mi_valid_o && (!mi_valid || mi_ready_o)) begin
            n_mi++; mi_valid <= 1; mi_id <= mi_bid;
            mi_data <= {rd(mi_next + 4), rd(mi_next)};
            mi_err <= {mi_next + 4 == err_word, mi_next == err_word};
            mi_next += 8; mi_left--;
        end
        if (md_valid && md_ready_o) md_valid <= 0;
        if (md_valid_o && Burst && md_burst_o) begin
            ck(!md_write_o && md_addr_o[4:0] == 0 && md_left == 0 && md_addr_o >= DdrCacheBase && md_addr_o < DdrCacheLimit, "D burst request");
            n_md_b++; md_left = 8; md_next = md_addr_o; md_bown = md_owner_o;
        end else if (md_left != 0 && !md_valid_o && (!md_valid || md_ready_o)) begin
            n_md_r++; md_valid <= 1; md_owner <= md_bown; md_err <= {md_next[31:2], 2'b0} == err_word;
            md_data <= rd(md_next); md_next += 4; md_left--;
        end else if (md_valid_o) begin
            ck(md_left == 0, "D request during a burst");
            md_valid <= 1; md_owner <= md_owner_o; md_err <= {md_addr_o[31:2], 2'b0} == err_word;
            if (md_write_o) begin
                n_md_w++; md_data <= 0;
                if ({md_addr_o[31:2], 2'b0} != err_word)
                    for (int b = 0; b < 4; b++) if (md_mask_o[b]) begin
                        logic [31:0] w; w = rd(md_addr_o); w[8*b +: 8] = md_data_o[8*b +: 8]; mem[{md_addr_o[31:2], 2'b0}] = w;
                    end
            end else begin n_md_r++; md_data <= rd(md_addr_o); end
        end
        if (!rst && posted) begin errors++; $display("ERROR posted write pending"); end
    end
    task automatic settle(); repeat (12) @(posedge clk); endtask
    // one fetch: returns (backend fetch count, data, error)
    task automatic fetch(input logic [31:0] a, output int n, output logic [63:0] dat, output logic [1:0] e);
        int n0; n0 = n_mi;
        @(negedge clk); i_valid = 1; i_addr = a; i_id = !i_id;
        do @(posedge clk); while (!i_ready_o);
        @(negedge clk); i_valid = 0;
        while (!i_valid_o) @(negedge clk);
        dat = i_data_o; e = i_error_o;
        ck(i_id_o == i_id, "I id");
        settle(); n = n_mi - n0;
    endtask
    task automatic dacc(input logic [31:0] a, input bit w, input logic [31:0] v, output int nr, output int nw,
                        output logic [31:0] dat, output bit e);
        int r0, w0; r0 = n_md_r; w0 = n_md_w;
        @(negedge clk); d_valid = 1; d_addr = a; d_write = w; d_data = v; d_mask = 4'hf; d_owner = d_owner + 1;
        do @(posedge clk); while (!d_ready_o);
        @(negedge clk); d_valid = 0;
        while (!d_valid_o) @(negedge clk);
        dat = d_data_o; e = d_error_o;
        ck(d_owner_o == d_owner, "D owner");
        settle(); nr = n_md_r - r0; nw = n_md_w - w0;
    endtask
    // ---- expected-result helpers ----
    task automatic expect_fetch(input logic [31:0] a, input int n_exp, input bit rej, input string tag);
        int n; logic [63:0] dat; logic [1:0] e;
        fetch(a, n, dat, e);
        if (rej) ck(e == 2'b11 && n == 0, $sformatf("%s fetch %h: expected reject, got err %b fetches %0d", tag, a, e, n));
        else ck(e == 0 && dat == {rd(a + 4), rd(a)} && n == n_exp,
                $sformatf("%s fetch %h: err %b fetches %0d (expected %0d) data ok %0d", tag, a, e, n, n_exp, dat == {rd(a + 4), rd(a)}));
    endtask
    task automatic expect_read(input logic [31:0] a, input int nr_exp, input string tag);
        int nr, nw; logic [31:0] dat; bit e;
        dacc(a, 0, 0, nr, nw, dat, e);
        ck(!e && dat == rd(a) && nr == nr_exp && nw == 0, $sformatf("%s read %h: reads %0d (expected %0d) err %0d data ok %0d", tag, a, nr, nr_exp, e, dat == rd(a)));
    endtask
    // ---- (a) same sequence in RAM and in the DDR window ----
    typedef struct packed { int n; logic [63:0] d; logic [1:0] e; } ires_t;
    typedef struct packed { int nr; int nw; logic [31:0] d; bit e; } dres_t;
    task automatic seq_i(input logic [31:0] base, output ires_t r [6]);
        logic [63:0] dat; logic [1:0] e; int n;
        fetch(base, r[0].n, r[0].d, r[0].e);              // miss: line fill
        fetch(base, r[1].n, r[1].d, r[1].e);              // hit
        fetch(base + 24, r[2].n, r[2].d, r[2].e);         // hit, last 8 B of the line
        err_word = base + 32 + 12;                         // error on one word of the next line
        fetch(base + 32, r[3].n, r[3].d, r[3].e);         // fill with an error beat (other word)
        fetch(base + 40, r[4].n, r[4].d, r[4].e);         // requested word is the error word
        err_word = 32'hffffffff;
        fetch(base + 32, r[5].n, r[5].d, r[5].e);         // line must not have been kept: refill
        // data words are region dependent; compare them against the model, keep only counts/errors
        ck(r[0].d == {rd(base + 4), rd(base)} && r[2].d == {rd(base + 28), rd(base + 24)}, "seq_i fill/hit data");
        for (int k = 0; k < 6; k++) r[k].d = 0;
    endtask
    task automatic seq_d(input logic [31:0] base, output dres_t r [9]);
        dacc(base, 0, 0, r[0].nr, r[0].nw, r[0].d, r[0].e);               // read miss: fill
        ck(r[0].d == rd(base), "seq_d read miss data");
        dacc(base + 4, 0, 0, r[1].nr, r[1].nw, r[1].d, r[1].e);           // hit
        dacc(base + 8, 1, 32'h1234abcd, r[2].nr, r[2].nw, r[2].d, r[2].e); // write hit: write-through
        dacc(base + 8, 0, 0, r[3].nr, r[3].nw, r[3].d, r[3].e);           // hit with new data
        ck(r[3].d == 32'h1234abcd, "seq_d write-through data");
        dacc(base + 64, 1, 32'h55aa55aa, r[4].nr, r[4].nw, r[4].d, r[4].e); // write miss
        dacc(base + 64, 0, 0, r[5].nr, r[5].nw, r[5].d, r[5].e);
        ck(r[5].d == 32'h55aa55aa, "seq_d write-miss data");
        err_word = base + 128 + 20;
        dacc(base + 128, 0, 0, r[6].nr, r[6].nw, r[6].d, r[6].e);         // fill with an error word elsewhere
        dacc(base + 148, 0, 0, r[7].nr, r[7].nw, r[7].d, r[7].e);         // requested word is the error word
        err_word = 32'hffffffff;
        dacc(base + 128, 0, 0, r[8].nr, r[8].nw, r[8].d, r[8].e);
        for (int k = 0; k < 9; k++) r[k].d = 0;
    endtask
    initial begin
        ires_t ir [6], id [6]; dres_t dr [9], dd [9];
        repeat (4) @(posedge clk); rst = 0; repeat (4) @(posedge clk);
        if (Mode == 0) begin
            int b0, b1, n0, n1;
            b0 = n_mi_b; n0 = n_mi; seq_i(32'h80001000, ir); b1 = n_mi_b; n1 = n_mi;
            ck(b1 == b0, "I RAM fills must not burst");
            b0 = n_mi_b; n0 = n_mi; seq_i(32'hC0002000, id);
            if (Burst) ck(n_mi_b - b0 == 4 && n_mi - n0 == 16, $sformatf("I DDR fills: bursts %0d beats %0d", n_mi_b - b0, n_mi - n0));
            else ck(n_mi_b == 0, "I bursts with BurstRead=0");
            for (int k = 0; k < 6; k++) ck(ir[k] == id[k], $sformatf("I step %0d: RAM n=%0d e=%b, DDR n=%0d e=%b", k, ir[k].n, ir[k].e, id[k].n, id[k].e));
            ck(ir[0].n == 4 && ir[1].n == 0 && ir[2].n == 0, $sformatf("I fill/hit counts %0d %0d %0d", ir[0].n, ir[1].n, ir[2].n));
            b0 = n_md_b; seq_d(32'h80002000, dr);
            ck(n_md_b == b0, "D RAM fills must not burst");
            b0 = n_md_b; n0 = n_md_r; seq_d(32'hC0003000, dd);
            if (Burst) ck(n_md_b - b0 == 5 && n_md_r - n0 == 40, $sformatf("D DDR fills: bursts %0d beats %0d", n_md_b - b0, n_md_r - n0));
            else ck(n_md_b == 0, "D bursts with BurstRead=0");
            for (int k = 0; k < 9; k++) ck(dr[k] == dd[k], $sformatf("D step %0d: RAM r=%0d w=%0d e=%0d, DDR r=%0d w=%0d e=%0d", k, dr[k].nr, dr[k].nw, dr[k].e, dd[k].nr, dd[k].nw, dd[k].e));
            ck(dr[0].nr == 8 && dr[1].nr == 0 && dr[2].nw == 1 && dr[3].nr == 0, "D fill/hit/write-through counts");
            // (b) boundaries, I: [IExecBase, IExecLimit)
            expect_fetch(IExecBase - 8, 0, 1, "below IExec");
            expect_fetch(IExecBase, 4, 0, "IExec base");
            expect_fetch(IExecLimit - 8, 4, 0, "IExec limit-8");
            expect_fetch(IExecLimit, 0, 1, "IExec limit");
            expect_fetch(RamLimit - 8, 4, 0, "RAM limit-8");
            expect_fetch(RamLimit, 0, 1, "RAM limit");
            // (c) Uncached carve-out inside the window: fetched every time, one backend access
            expect_fetch(UncBase, 1, 0, "uncached I"); expect_fetch(UncBase, 1, 0, "uncached I again");
            expect_fetch(UncLimit, 4, 0, "after uncached I");
            // (b) boundaries, D: [DdrCacheBase, DdrCacheLimit)
            expect_read(DdrCacheBase - 4, 1, "below DdrCache"); expect_read(DdrCacheBase - 4, 1, "below DdrCache again");
            expect_read(DdrCacheBase + 4, 8, "DdrCache base line"); expect_read(DdrCacheBase, 0, "DdrCache base hit");
            expect_read(DdrCacheLimit - 4, 8, "DdrCache limit-4"); expect_read(DdrCacheLimit - 4, 0, "DdrCache limit-4 hit");
            expect_read(DdrCacheLimit, 1, "DdrCache limit"); expect_read(DdrCacheLimit, 1, "DdrCache limit again");
            expect_read(UncBase + 4, 1, "uncached D"); expect_read(UncBase + 4, 1, "uncached D again");
            if (Burst) $display("BURST_COV i_bursts=%0d d_bursts=%0d", n_mi_b, n_md_b);
        end else begin
            // defaults: RAM unchanged, DDR fetch rejected, DDR data uncached
            expect_fetch(32'h80001000, 4, 0, "off RAM fill"); expect_fetch(32'h80001000, 0, 0, "off RAM hit");
            expect_fetch(32'hC0002000, 0, 1, "off DDR fetch"); expect_fetch(32'hC0000000, 0, 1, "off DDR base fetch");
            expect_read(32'h80002000, 8, "off RAM fill"); expect_read(32'h80002004, 0, "off RAM hit");
            expect_read(32'hC0003000, 1, "off DDR read"); expect_read(32'hC0003000, 1, "off DDR read again");
        end
        if (errors) $fatal(1, "tb_cache_regions: %0d errors", errors);
        $display("V2_PASS checks=%0d", checks);
        $finish;
    end
    initial begin #5000000; $fatal(1, "timeout"); end
endmodule
module tb_cache_regions; tb_cache_regions_core #(.Mode(0)) t(); endmodule
module tb_cache_regions_off; tb_cache_regions_core #(.Mode(1)) t(); endmodule
module tb_cache_regions_burst; tb_cache_regions_core #(.Mode(0), .Burst(1)) t(); endmodule
module tb_cache_regions_burst_off; tb_cache_regions_core #(.Mode(1), .Burst(1)) t(); endmodule
// bad parameters: each must stop at time 0 with the named fatal
module tb_cache_regions_bad_align; tb_cache_regions_core #(.IExecBase(32'hC0000010)) t(); endmodule
module tb_cache_regions_bad_order; tb_cache_regions_core #(.DdrCacheBase(32'hC0010000), .DdrCacheLimit(32'hC0010000)) t(); endmodule
module tb_cache_regions_bad_overlap_i; tb_cache_regions_core #(.IExecBase(32'h80007000), .IExecLimit(32'hC0010000)) t(); endmodule
module tb_cache_regions_bad_overlap_d; tb_cache_regions_core #(.DdrCacheBase(32'h7FFFF000), .DdrCacheLimit(32'h80000020)) t(); endmodule
module tb_cache_regions_bad_base_only; tb_cache_regions_core #(.DdrCacheLimit(32'h0)) t(); endmodule
