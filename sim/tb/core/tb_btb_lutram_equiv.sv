// Lockstep equivalence: branch_predictor LutRam=0 (FF tables, reset/clear clear them) vs LutRam=1 (tables not cleared,
// LUT-RAM). Same configuration as cpu_subsys (64 entries, 2 ways, 12-bit tags, RAS 8, StrongAllocate). Random training
// and queries over a small PC pool (so entries hit, alias and get replaced), random clear and reset pulses, the LutRam=1 copy starts
// from X tables and keeps stale entries over every clear/reset, so "not cleared" is exercised. Every cycle taken/slot/target
// must be equal. +cycles=N (default 200000), +seed=S.
`timescale 1ns/1ps
module tb_btb_lutram_equiv;
    logic clk = 0, rst = 1, clear = 0;
    always #5 clk = ~clk;
    logic [31:0] qpc, tpc, tnext, tinsn;
    logic train, is_ctl, is_cond, taken;
    wire t0, s0, t1, s1; wire [31:0] g0, g1;
    branch_predictor #(.Entries(64), .RasDepth(8), .Ways(2), .StrongAllocate(1), .TagBits(12), .LutRam(0)) ref_i (
        .clk_i(clk), .rst_i(rst), .clear_i(clear), .query_pc_i(qpc), .taken_o(t0), .slot_o(s0), .target_o(g0),
        .train_i(train), .is_control_i(is_ctl), .is_conditional_i(is_cond), .actual_taken_i(taken),
        .train_pc_i(tpc), .actual_next_i(tnext), .train_insn_i(tinsn));
    branch_predictor #(.Entries(64), .RasDepth(8), .Ways(2), .StrongAllocate(1), .TagBits(12), .LutRam(1)) dut_i (
        .clk_i(clk), .rst_i(rst), .clear_i(clear), .query_pc_i(qpc), .taken_o(t1), .slot_o(s1), .target_o(g1),
        .train_i(train), .is_control_i(is_ctl), .is_conditional_i(is_cond), .actual_taken_i(taken),
        .train_pc_i(tpc), .actual_next_i(tnext), .train_insn_i(tinsn));
    int seed = 1, cycles = 200000, hits = 0, errors = 0;
    logic [31:0] pool [64];
    function automatic logic [31:0] insn_for(input int k);
        // mix of jal/jalr with link registers (RAS push/pop), branches and non-control instructions
        case (k % 6)
            0: return 32'h0000_00ef;                 // jal ra
            1: return 32'h0000_8067;                 // jalr x0, 0(ra) = ret
            2: return 32'h0000_80e7;                 // jalr ra, 0(ra)
            3: return 32'h0000_0063;                 // beq
            4: return 32'h0000_006f;                 // jal x0
            default: return 32'h0000_0013;           // addi
        endcase
    endfunction
    initial begin
        void'($value$plusargs("seed=%d", seed));
        void'($value$plusargs("cycles=%d", cycles));
        for (int i = 0; i < 64; i++) pool[i] = {$random(seed)} & 32'h000F_FFF8 | (i[0] ? 32'h4 : 0) | 32'h8000_0000;
        // the LutRam=1 copy starts with X tables (no reset) and keeps stale entries over every clear/reset below
        qpc = 0; tpc = 0; tnext = 0; tinsn = 0; train = 0; is_ctl = 0; is_cond = 0; taken = 0;
        repeat (3) @(posedge clk);
        rst = 0;
        for (int c = 0; c < cycles; c++) begin
            @(negedge clk);
            if (t0 !== t1 || (t0 && (s0 !== s1 || g0 !== g1))) begin
                errors++;
                if (errors <= 10) $display("MISMATCH cycle %0d qpc %h: ref %b/%b/%h dut %b/%b/%h", c, qpc, t0, s0, g0, t1, s1, g1);
            end
            if (t0) hits++;
            qpc = pool[{$random(seed)} % 64] + (({$random(seed)} % 4 == 0) ? 32'h4 : 0);
            train = {$random(seed)} % 3 != 0;
            begin
                automatic int k = {$random(seed)} % 64;
                tpc = pool[k]; tinsn = insn_for({$random(seed)} % 6);
                is_ctl = {$random(seed)} % 5 != 0; is_cond = tinsn[6:0] == 7'h63; taken = {$random(seed)} % 4 != 0;
                tnext = taken ? pool[{$random(seed)} % 64] : tpc + 4;
            end
            clear = {$random(seed)} % 4000 == 0;
            rst = {$random(seed)} % 20000 == 0;
        end
        $display("BTB_EQUIV cycles=%0d hits=%0d errors=%0d", cycles, hits, errors);
        if (errors == 0 && hits > cycles / 50) $display("V2_PASS checks=1");
        else $fatal(1, "BTB_EQUIV FAIL");
        $finish;
    end
endmodule
