// Linux D1/D2 SoC simulation: soc_linux_top with the ddr_v5_model HMIC stand-in (sim/soc_model, 32 MiB unless
// +LINES_AW is overridden at compile time), a UART host model on the board pins and the local-RAM firmware
// ram-low/ram-high.hex. UART bit time = +baud_div * 16 CPU clocks (default 1, matching divisor 1 in firmware).
// The host prints every received line ("UART| ..."); when a received line equals +rx_prompt (default "RX?") it
// sends +rx_text (default "ping") followed by '\n'. PASS: the firmware writes 1 to tohost (0x8000_1FF0, seen
// on the retirement stream) and a console line starts with +pass_line (default "D1 PASS"); a tohost value other
// than 1, a console line starting with "D1 FAIL"/"D2 FAIL", or the timeout fails.
// +script=<file>: host script mode (rvmon loader tests, Linux boot). One command per line:
//   W <text>   wait for a received console line that starts with <text> (lines before it are only printed)
//   X <text>   the next received console line must start with <text>
//   S <hex>    send bytes (hex pairs, no spaces)
//   T <ns>     wait
//   R <text>   wait until <text> appears in the received byte stream (also inside an unfinished line, e.g. a
//              shell prompt); the stream before the match is dropped
//   U <div>    change the host UART rate to ClockHz / (16 * div) (rvmon 'S' tests)
//   K <ns>     hold KEY0 (CPU reset) for <ns>; the debug trace (Trace = 1) survives it
//   P <addr> <file>  backdoor-preload a binary file into the DDR model at byte address <addr> (hex, 0xC... CPU
//              address; needs sim/linux/ddr_sparse_model.sv, i.e. the tb_soc_linux_m4 top)
// Tops: tb_soc_linux (32 MiB DDR window, ddr_v5_model), tb_soc_linux_m4 (1 GiB window, 256 MiB executable,
// the soc_linux_top board defaults, sparse DDR model) and its MMU / MMU + debug trace variants (_mmu, _mmu_trace).
// The script runs in parallel with the tohost / pass_line checks above; reaching its end without a mismatch is
// required for PASS (+script mode only).
`timescale 1ns/1ps
module tb_soc_linux_core #(parameter logic [31:0] DdrBytes = 32'h02000000, ExecBytes = 32'h02000000, parameter bit Mmu = 0,
    parameter bit Trace = 0, parameter bit LineBuf = 0, parameter bit Burst = 0, parameter integer DCacheBytes = 2048,
    parameter integer ICacheBytes = 16384, parameter bit BtbLutRam = 0, parameter bit IMetaLutRam = 0);
    import cpu_types_pkg::*;
    logic free_clk = 0; always #18.5185185 free_clk = ~free_clk;
    logic ref_clk = 0; always #4 ref_clk = ~ref_clk;
    logic uart_rx = 1, key0_n = 1, key1_n = 1;
    wire uart_tx; wire [7:0] led;
`ifdef SOC_NPU
    wire tb_phy_rstn;
`endif
    wire [3:0] dqs, dqs_n; wire [31:0] dq;
`ifdef SOC_NPU
    // Linux + NPU + Ethernet SoC (docs/soc/linux_npu_eth_plan.md): Ethernet front end not built; the TB feeds the
    // v5proto host link through the front end's datagram interface (script commands H / Q below).
    soc_linux_npu_top #(.POR_CYCLES(200), .BLINK_CYCLES(1000), .CPU_DEBOUNCE(4), .CPU_LED_CYCLES(1000), .DEBOUNCE_CYCLES(4),
        .DDR_BYTES(DdrBytes), .DDR_EXEC_BYTES(ExecBytes), .MMU(Mmu), .TRACE(Trace), .DDR_LINEBUF(LineBuf), .DDR_BURST(Burst), .DCACHE_BYTES(DCacheBytes), .ICACHE_BYTES(ICacheBytes), .BTB_LUTRAM(BtbLutRam), .ICACHE_META_LUTRAM(IMetaLutRam),
        .ENABLE_ETH(0), .PHY_RST_CYCLES(4), .SOFT_KEY_CYCLES(300), .SOFT_IDLE_CYCLES(100), .SOFT_TAIL_CYCLES(50)) dut (
        .free_clk(free_clk), .ref_clk_p(ref_clk), .ref_clk_n(!ref_clk), .key0_n(key0_n), .key1_n(key1_n),
        .uart_rx(uart_rx), .led(led), .uart_tx(uart_tx),
        .mem_cs_n(), .mem_rst_n(), .mem_ck(), .mem_ck_n(), .mem_cke(), .mem_ras_n(), .mem_cas_n(), .mem_we_n(), .mem_odt(),
        .mem_a(), .mem_ba(), .mem_dqs(dqs), .mem_dqs_n(dqs_n), .mem_dq(dq), .mem_dm(),
        .rgmii_rxc(1'b0), .rgmii_rx_ctl(1'b0), .rgmii_rxd(4'd0), .rgmii_txc(), .rgmii_tx_ctl(), .rgmii_txd(), .phy_rstn(tb_phy_rstn));
    // soft reset key observation (script command E drives KEY1)
    always @(tb_phy_rstn) $display("TB PHY_RSTN %b at %0t", tb_phy_rstn, $time);
    always @(dut.nrst_n) $display("TB NRST_N %b at %0t host_link_st_ok=%0d", dut.nrst_n, $time, dut.st_ok);
    always @(dut.soft_active) $display("TB PLL_RST %b at %0t", dut.soft_active, $time);
    // datagram source / sink in place of v5_eth_front (rx_valid/rx_data/rx_last/rx_re, tx_we/tx_wd/tx_end)
    logic [7:0] dg_rx [$]; logic [7:0] dg_tx [$]; logic [7:0] dg_done [$][$];
    logic tb_rxv = 0, tb_rxl = 0; logic [7:0] tb_rxd = 0;
    initial begin
        force dut.e_rx_valid = tb_rxv;
        force dut.e_rx_data = tb_rxd;
        force dut.e_rx_last = tb_rxl;
    end
    always @(negedge dut.core_clk) begin
        tb_rxv <= dg_rx.size() != 0; tb_rxl <= dg_rx.size() == 1; tb_rxd <= dg_rx.size() != 0 ? dg_rx[0] : 8'h00;
    end
    always @(posedge dut.core_clk) begin
        if (dut.e_pop) void'(dg_rx.pop_front());
        if (dut.e_tx_we) dg_tx.push_back(dut.tx_d);
        if (dut.e_tx_end) begin dg_done.push_back(dg_tx); dg_tx.delete(); end
    end
    bit npu_dbg = 0;
    initial npu_dbg = $test$plusargs("npu_dbg");
    always @(posedge dut.core_clk) if (npu_dbg && (dut.soc_req || dut.soc_gnt))
        $display("NPUDBG %0t req=%b gnt=%b we=%b addr=%h idle=%b rst_n=%b", $time, dut.soc_req, dut.soc_gnt, dut.soc_we,
                 dut.soc_addr, dut.link_idle, dut.rst_n);
    always @(posedge dut.u_cpu.clk) if (npu_dbg && (dut.u_cpu.l_arvalid[1] || dut.u_cpu.l_awvalid[1] || dut.u_cpu.g_npu.nb_req))
        $display("NPUDBG-C %0t ar=%b aw=%b w=%b l1npu=%b araddr=%h nbreq=%b nbready=%b", $time, dut.u_cpu.l_arvalid[1],
                 dut.u_cpu.l_awvalid[1], dut.u_cpu.l_wvalid[1], dut.u_cpu.l1_npu, dut.u_cpu.l_araddr[63:32],
                 dut.u_cpu.g_npu.nb_req, dut.u_cpu.g_npu.nb_ready);
`else
    soc_linux_top #(.POR_CYCLES(200), .BLINK_CYCLES(1000), .CPU_DEBOUNCE(4), .CPU_LED_CYCLES(1000),
        .DDR_BYTES(DdrBytes), .DDR_EXEC_BYTES(ExecBytes), .MMU(Mmu), .TRACE(Trace), .DDR_LINEBUF(LineBuf), .DDR_BURST(Burst), .DCACHE_BYTES(DCacheBytes), .ICACHE_BYTES(ICacheBytes), .BTB_LUTRAM(BtbLutRam), .ICACHE_META_LUTRAM(IMetaLutRam)) dut (
        .free_clk(free_clk), .ref_clk_p(ref_clk), .ref_clk_n(!ref_clk), .key0_n(key0_n), .key1_n(1'b1),
        .uart_rx(uart_rx), .led(led), .uart_tx(uart_tx),
        .mem_cs_n(), .mem_rst_n(), .mem_ck(), .mem_ck_n(), .mem_cke(), .mem_ras_n(), .mem_cas_n(), .mem_we_n(), .mem_odt(),
        .mem_a(), .mem_ba(), .mem_dqs(dqs), .mem_dqs_n(dqs_n), .mem_dq(dq), .mem_dm());
`endif
    wire clk = dut.u_cpu.clk;
    int baud_div = 1;
    string rx_prompt = "RX?", rx_text = "ping", pass_line = "D1 PASS";
    longint timeout_ns = 50000000;
    // ---------------- UART host ----------------
    real bit_ns;
    string line = "";
    string rxq [$];
    string tail = "";
    int tail_ver = 0;          // bumped on every received byte (cheap change test for R)
    string script = "";
    bit script_done = 0, no_tohost = 0;   // +no_tohost (Linux boot): PASS = script complete + pass_line, no tohost
    bit passed = 0, failed = 0, send_req = 0;
    task automatic send_byte(input logic [7:0] b);
        uart_rx = 0; #(bit_ns);
        for (int i = 0; i < 8; i++) begin uart_rx = b[i]; #(bit_ns); end
        uart_rx = 1; #(bit_ns);
    endtask
    initial forever begin
        logic [7:0] b;
        @(negedge uart_tx);
        #(bit_ns * 1.5);
        for (int i = 0; i < 8; i++) begin b[i] = uart_tx; #(bit_ns); end
        if (uart_tx !== 1) begin $display("ERROR UART framing"); failed = 1; end
        if (b == 8'h0a) begin
            $display("UART| %s", line);
            rxq.push_back(line);
            tail = {tail, "\n"};
            if (line.len() >= pass_line.len() && line.substr(0, pass_line.len() - 1) == pass_line) passed = 1;
            if (line.len() >= 7 && (line.substr(0, 6) == "D1 FAIL" || line.substr(0, 6) == "D2 FAIL")) failed = 1;
            if (line == rx_prompt) send_req = 1;
            line = "";
        end else if (b != 8'h0d) begin line = {line, string'(b)}; tail = {tail, string'(b)}; end
        if (tail.len() > 512) tail = tail.substr(tail.len() - 512, tail.len() - 1);
        tail_ver++;
    end
    reg [7:0] pbuf [0:16777215];
    task automatic preload(input string arg);
        int sp, fd, n; logic [31:0] addr; string path;
        sp = 0;
        while (sp < arg.len() && arg[sp] != " ") sp++;
        addr = arg.substr(0, sp - 1).atohex();
        path = arg.substr(sp + 1, arg.len() - 1);
        fd = $fopen(path, "rb");
        if (fd == 0) begin $display("ERROR preload: cannot open %s", path); failed = 1; return; end
        n = $fread(pbuf, fd);
        $fclose(fd);
        for (int i = 0; i < n; i += 4)
            dut.I_ips_ddr_top.poke(addr - 32'hC0000000 + i, {pbuf[i + 3], pbuf[i + 2], pbuf[i + 1], pbuf[i]});
        $display("TB preload %0d bytes at %h from %s", n, addr, path);
    endtask
    function automatic bit starts(input string s, input string p);
        return s.len() >= p.len() && (p.len() == 0 || s.substr(0, p.len() - 1) == p);
    endfunction
    initial begin
        int fd, code; string cmd, arg, l;
        longint t;
        #1;
        if (script != "") begin
            fd = $fopen(script, "r");
            if (fd == 0) begin $display("ERROR cannot open script %s", script); failed = 1; end
            else while (!$feof(fd) && !failed) begin
                l = "";
                code = $fgets(l, fd);
                if (l.len() > 0 && l[l.len() - 1] == "\n") l = l.substr(0, l.len() - 2);
                if (l.len() > 0 && l[l.len() - 1] == "\r") l = l.substr(0, l.len() - 2);
                if (l.len() < 1) continue;
                cmd = l.substr(0, 0);
                arg = l.len() > 2 ? l.substr(2, l.len() - 1) : "";
                if (cmd == "W") begin
                    automatic bit hit = 0;
                    while (!hit && !failed) begin
                        while (rxq.size() == 0 && !failed) @(posedge clk);
                        if (rxq.size() > 0) hit = starts(rxq.pop_front(), arg);
                    end
                end else if (cmd == "X") begin
                    while (rxq.size() == 0 && !failed) @(posedge clk);
                    if (rxq.size() > 0) begin
                        string got; got = rxq.pop_front();
                        if (!starts(got, arg)) begin $display("ERROR script expected '%s' got '%s'", arg, got); failed = 1; end
                    end
                end else if (cmd == "S") begin
                    for (int i = 0; i + 1 < arg.len(); i += 2) send_byte(arg.substr(i, i + 1).atohex());
                end else if (cmd == "T") begin
                    t = arg.atoi(); #(t);
                end else if (cmd == "R") begin
                    automatic int at = -1;
                    while (at < 0 && !failed) begin
                        for (int i = 0; i + arg.len() <= tail.len(); i++)
                            if (tail.substr(i, i + arg.len() - 1) == arg) begin at = i; break; end
                        if (at < 0) begin   // poll on the clock (Verilator: no waits on non-signal expressions)
                            automatic int v = tail_ver;
                            while (tail_ver == v && !failed) @(posedge clk);
                        end
                    end
                    if (at >= 0) begin tail = tail.substr(at + arg.len(), tail.len() - 1); rxq.delete(); end
                end else if (cmd == "U") begin       // U <div>: host UART bit time = div * 16 CPU clocks
                    baud_div = arg.atoi(); bit_ns = 10.0 * 16 * baud_div;
                end else if (cmd == "P") begin
                    preload(arg);
`ifdef SOC_NPU
                end else if (cmd == "D") begin       // D <0|1>: drive KEY0 (0 = held, CPU in reset) and continue
                    key0_n = arg.atoi() != 0;
                end else if (cmd == "E") begin       // E <0|1>: drive KEY1 (0 = pressed)
                    key1_n = arg.atoi() != 0;
                end else if (cmd == "F") begin       // F <0|1>: 0 = force the soft-reset idle condition false (busy), 1 = release
                    if (arg.atoi() == 0) force dut.idle_core = 1'b0; else release dut.idle_core;
                end else if (cmd == "H") begin       // H <hex>: send one UDP datagram (v5proto request) to the host link
                    while (dg_rx.size() != 0) @(posedge clk);
                    for (int i = 0; i + 1 < arg.len(); i += 2) dg_rx.push_back(arg.substr(i, i + 1).atohex());
                end else if (cmd == "Q") begin       // Q <hex>: the next response datagram must equal <hex> exactly
                    automatic string got = "";
                    t = 0;
                    while (dg_done.size() == 0 && !failed && t < 2000000) begin @(posedge clk); t++; end
                    if (dg_done.size() == 0) begin $display("ERROR script: no response datagram"); failed = 1; end
                    else begin
                        foreach (dg_done[0][i]) got = {got, $sformatf("%02x", dg_done[0][i])};
                        void'(dg_done.pop_front());
                        if (got != arg) begin $display("ERROR script expected datagram %s got %s", arg, got); failed = 1; end
                        else $display("TB datagram ok %s", got.len() > 48 ? {got.substr(0, 47), "..."} : got);
                    end
`endif
                end else if (cmd == "K") begin       // K <ns>: hold KEY0 (CPU reset) for ns
                    key0_n = 0; t = arg.atoi(); #(t); key0_n = 1;
                    $display("TB KEY0 pulse %0d ns at %0t", t, $time);
                end
            end
            script_done = 1;
            $display("TB script complete");
        end
    end
    initial forever begin
        while (!send_req) @(posedge clk);
        send_req = 0;
        #(bit_ns * 20);
        for (int i = 0; i < rx_text.len(); i++) send_byte(rx_text[i]);
        send_byte(8'h0a);
    end
    // ---------------- debug: retirement ring, dumped on the first trap of cause +dump_cause (default 7) ----------
    // Each entry: retirement (pc, insn, rd, value, memory address/data) or a trap (pc, cause, tval). +dump_cause=-1 off.
    localparam int RingN = 1024;
    logic [31:0] r_pc [RingN], r_insn [RingN], r_val [RingN], r_ma [RingN], r_md [RingN], r_np [RingN];
    logic [7:0] r_rd [RingN]; logic [3:0] r_wm [RingN], r_rm [RingN]; bit r_trap [RingN];
    int r_wp = 0, dump_cause = 7, dumped = 0;
    longint r_cyc [RingN];
    always @(posedge clk) begin
        for (int n = 0; n < 2; n++) if (dut.u_cpu.retired[n].valid) begin
            r_pc[r_wp] = dut.u_cpu.retired[n].pc; r_insn[r_wp] = dut.u_cpu.retired[n].insn; r_rd[r_wp] = dut.u_cpu.retired[n].rd;
            r_val[r_wp] = dut.u_cpu.retired[n].value; r_ma[r_wp] = dut.u_cpu.retired[n].mem_addr; r_np[r_wp] = dut.u_cpu.retired[n].next_pc;
            r_md[r_wp] = dut.u_cpu.retired[n].mem_wmask != 0 ? dut.u_cpu.retired[n].mem_wdata : dut.u_cpu.retired[n].mem_rdata;
            r_wm[r_wp] = dut.u_cpu.retired[n].mem_wmask; r_rm[r_wp] = dut.u_cpu.retired[n].mem_rmask; r_trap[r_wp] = 0;
            r_cyc[r_wp] = $time; r_wp = (r_wp + 1) % RingN;
        end
        if (dut.u_cpu.u_ss.u_cpu.trap_o) begin
            r_pc[r_wp] = dut.u_cpu.u_ss.u_cpu.trap_pc_o; r_insn[r_wp] = dut.u_cpu.u_ss.u_cpu.trap_cause_o;
            r_val[r_wp] = dut.u_cpu.u_ss.u_cpu.trap_tval_o; r_trap[r_wp] = 1; r_cyc[r_wp] = $time; r_wp = (r_wp + 1) % RingN;
            if (!dumped && dump_cause >= 0 && dut.u_cpu.u_ss.u_cpu.trap_cause_o == dump_cause) begin
                dumped = 1;
                $display("RING dump: trap cause %0d at pc %08h tval %08h, last %0d events (oldest first)", dump_cause,
                         dut.u_cpu.u_ss.u_cpu.trap_pc_o, dut.u_cpu.u_ss.u_cpu.trap_tval_o, RingN);
                for (int k = 0; k < RingN; k++) begin
                    automatic int i = (r_wp + k) % RingN;
                    if (r_trap[i]) $display("RING %0d TRAP pc=%08h cause=%08h tval=%08h", r_cyc[i], r_pc[i], r_insn[i], r_val[i]);
                    else $display("RING %0d %08h %08h x%0d=%08h np=%08h%s", r_cyc[i], r_pc[i], r_insn[i], r_rd[i], r_val[i], r_np[i],
                                  r_wm[i] != 0 ? $sformatf(" W[%08h]=%08h/%h", r_ma[i], r_md[i], r_wm[i]) :
                                  r_rm[i] != 0 ? $sformatf(" R[%08h]=%08h/%h", r_ma[i], r_md[i], r_rm[i]) : "");
                end
            end
        end
    end
    // ---------------- debug: per-cycle pipeline view while +watch_pc (or +4) is in EX/MEM/WB ----------------
    logic [31:0] watch_pc = 0;
    always @(posedge clk) if (watch_pc != 0) begin
        automatic bit hit = 0;
        for (int n = 0; n < 2; n++)
            if ((dut.u_cpu.u_ss.u_cpu.ex_q[n].valid && (dut.u_cpu.u_ss.u_cpu.ex_q[n].pc & ~32'h7) == watch_pc) ||
                (dut.u_cpu.u_ss.u_cpu.mem_q[n].valid && (dut.u_cpu.u_ss.u_cpu.mem_q[n].pc & ~32'h7) == watch_pc) ||
                (dut.u_cpu.u_ss.u_cpu.wb_q[n].valid && (dut.u_cpu.u_ss.u_cpu.wb_q[n].pc & ~32'h7) == watch_pc)) hit = 1;
        if (hit) begin
            $display("WATCH %0d EX0 v%0d %08h op%0d a%0d/%0d np=%08h pr=%08h defer_ok=%0d go=%0d | EX1 v%0d %08h np=%08h pr=%08h defer_ok=%0d",
                $time, dut.u_cpu.u_ss.u_cpu.ex_q[0].valid, dut.u_cpu.u_ss.u_cpu.ex_q[0].pc, dut.u_cpu.u_ss.u_cpu.ex_operands_ready[0],
                dut.u_cpu.u_ss.u_cpu.ex_a_ready[0], dut.u_cpu.u_ss.u_cpu.ex_b_ready[0],
                dut.u_cpu.u_ss.u_cpu.ex_complete[0].next_pc, dut.u_cpu.u_ss.u_cpu.ex_q[0].predicted_next,
                dut.u_cpu.u_ss.u_cpu.defer_ok[0], dut.u_cpu.u_ss.u_cpu.ex_go[0],
                dut.u_cpu.u_ss.u_cpu.ex_q[1].valid, dut.u_cpu.u_ss.u_cpu.ex_q[1].pc,
                dut.u_cpu.u_ss.u_cpu.ex_complete[1].next_pc, dut.u_cpu.u_ss.u_cpu.ex_q[1].predicted_next, dut.u_cpu.u_ss.u_cpu.defer_ok[1]);
            $display("WATCH %0d MEM0 v%0d %08h defer%0d a=%08h b=%08h np=%08h pr=%08h | MEM1 v%0d %08h defer%0d np=%08h pr=%08h | mem_redirect=%0d pc=%08h prune=%0d kill_q=%0d",
                $time, dut.u_cpu.u_ss.u_cpu.mem_q[0].valid, dut.u_cpu.u_ss.u_cpu.mem_q[0].pc, dut.u_cpu.u_ss.u_cpu.mem_defer_q[0],
                dut.u_cpu.u_ss.u_cpu.mem_q[0].a, dut.u_cpu.u_ss.u_cpu.mem_q[0].b,
                dut.u_cpu.u_ss.u_cpu.mres[0].next_pc, dut.u_cpu.u_ss.u_cpu.mem_q[0].predicted_next,
                dut.u_cpu.u_ss.u_cpu.mem_q[1].valid, dut.u_cpu.u_ss.u_cpu.mem_q[1].pc, dut.u_cpu.u_ss.u_cpu.mem_defer_q[1],
                dut.u_cpu.u_ss.u_cpu.mres[1].next_pc, dut.u_cpu.u_ss.u_cpu.mem_q[1].predicted_next,
                dut.u_cpu.u_ss.u_cpu.mem_redirect, dut.u_cpu.u_ss.u_cpu.mem_redirect_pc, dut.u_cpu.u_ss.u_cpu.mem_prune, dut.u_cpu.u_ss.u_cpu.mem_kill_q);
            $display("WATCH %0d WB0 v%0d %08h done%0d np=%08h | WB1 v%0d %08h | ex_move=%0d mem_move=%0d branch_redirect=%0d redirect_pc=%08h flush_fetch=%0d core_kill=%0d kill_q=%0d",
                $time, dut.u_cpu.u_ss.u_cpu.wb_q[0].valid, dut.u_cpu.u_ss.u_cpu.wb_q[0].pc, dut.u_cpu.u_ss.u_cpu.wb_q[0].done,
                dut.u_cpu.u_ss.u_cpu.wb_q[0].next_pc, dut.u_cpu.u_ss.u_cpu.wb_q[1].valid, dut.u_cpu.u_ss.u_cpu.wb_q[1].pc,
                dut.u_cpu.u_ss.u_cpu.ex_move, dut.u_cpu.u_ss.u_cpu.mem_move, dut.u_cpu.u_ss.u_cpu.branch_redirect,
                dut.u_cpu.u_ss.u_cpu.redirect_pc, dut.u_cpu.u_ss.u_cpu.flush_fetch, dut.u_cpu.u_ss.u_cpu.core_kill,
                dut.u_cpu.u_ss.u_cpu.branch_kill_q);
        end
    end
    // ---------------- debug: +hb_us=N prints a heartbeat every N us of simulated time ----------------
    int hb_us = 0;
    longint retired_n = 0;
    always @(posedge clk) for (int n = 0; n < 2; n++) if (dut.u_cpu.retired[n].valid) retired_n++;
    initial begin
        #1;
        if (hb_us > 0) forever begin
            #(longint'(hb_us) * 1000);
            $display("HB t=%0t ns retired=%0d cpu_rst=%0d mem_ready=%0d uart_tx=%0d", $time, retired_n,
                     dut.u_cpu.rst, dut.u_cpu.mem_ready_sync, uart_tx);
        end
    end
    // ---------------- debug: +prof_us=N profile line every N us: last retired PC, retirements and traps by cause --
    int prof_us = 0;
    logic [31:0] c_ih0 = 0, c_im0 = 0, c_dh0 = 0, c_dm0 = 0;
    logic [31:0] last_pc = 0;
    longint p_ret = 0, p_irq_t = 0, p_irq_s = 0, p_irq_e = 0, p_exc [16], p_lr = 0, p_sc_ok = 0, p_sc_fail = 0, p_amo = 0;
    always @(posedge clk) begin
        for (int n = 0; n < 2; n++) if (dut.u_cpu.retired[n].valid) begin
            automatic logic [31:0] i = dut.u_cpu.retired[n].insn;
            last_pc = dut.u_cpu.retired[n].pc; p_ret++;
            if (i[6:0] == 7'h2f && i[14:12] == 3'd2) begin
                if (i[31:27] == 5'h02) p_lr++;
                else if (i[31:27] == 5'h03) begin if (dut.u_cpu.retired[n].value == 0) p_sc_ok++; else p_sc_fail++; end
                else p_amo++;
            end
        end
        if (dut.u_cpu.u_ss.u_cpu.trap_o) begin
            automatic logic [31:0] c = dut.u_cpu.u_ss.u_cpu.trap_cause_o;
            if (c == 32'h80000007) p_irq_t++; else if (c == 32'h80000003) p_irq_s++; else if (c[31]) p_irq_e++;
            else p_exc[c[3:0]]++;
        end
    end
    initial begin
        #1;
        if (prof_us > 0) forever begin
            #(longint'(prof_us) * 1000);
            begin
                automatic logic [31:0] ih = dut.u_cpu.u_ss.u_cache.u_native.gen_cache.ihits, im = dut.u_cpu.u_ss.u_cache.u_native.gen_cache.imisses;
                automatic logic [31:0] dh = dut.u_cpu.u_ss.u_cache.u_native.gen_cache.dhits, dm = dut.u_cpu.u_ss.u_cache.u_native.gen_cache.dmisses;
                $display("PROFC t=%0t ihit=%0d imiss=%0d dhit=%0d dmiss=%0d", $time, ih - c_ih0, im - c_im0, dh - c_dh0, dm - c_dm0);
                c_ih0 = ih; c_im0 = im; c_dh0 = dh; c_dm0 = dm;
            end
            $display("PROF t=%0t pc=%08h ret=%0d tirq=%0d sirq=%0d eirq=%0d lr=%0d sc_ok=%0d sc_fail=%0d amo=%0d exc: ill=%0d lmis=%0d smis=%0d ecallU=%0d ecallM=%0d lfault=%0d sfault=%0d brk=%0d",
                     $time, last_pc, p_ret, p_irq_t, p_irq_s, p_irq_e, p_lr, p_sc_ok, p_sc_fail, p_amo, p_exc[2], p_exc[4], p_exc[6], p_exc[8], p_exc[11], p_exc[5], p_exc[7], p_exc[3]);
            p_ret = 0; p_irq_t = 0; p_irq_s = 0; p_irq_e = 0; p_lr = 0; p_sc_ok = 0; p_sc_fail = 0; p_amo = 0; for (int k = 0; k < 16; k++) p_exc[k] = 0;
        end
    end
    // ---------------- tohost on the retirement stream ----------------
    int tohost = 0;
    always @(posedge clk) for (int n = 0; n < 2; n++)
        if (dut.u_cpu.retired[n].valid && dut.u_cpu.retired[n].mem_wmask != 0 && dut.u_cpu.retired[n].mem_addr == 32'h80001ff0)
            tohost = dut.u_cpu.retired[n].mem_wdata;
    initial begin
        void'($value$plusargs("baud_div=%d", baud_div));
        void'($value$plusargs("rx_prompt=%s", rx_prompt));
        void'($value$plusargs("rx_text=%s", rx_text));
        void'($value$plusargs("pass_line=%s", pass_line));
        void'($value$plusargs("timeout_ns=%d", timeout_ns));
        begin int ms; if ($value$plusargs("timeout_ms=%d", ms)) timeout_ns = longint'(ms) * 1000000; end   // > 4.29 s
        void'($value$plusargs("script=%s", script));
        no_tohost = $test$plusargs("no_tohost");
        void'($value$plusargs("dump_cause=%d", dump_cause));
        void'($value$plusargs("watch_pc=%h", watch_pc));
        void'($value$plusargs("hb_us=%d", hb_us));
        void'($value$plusargs("prof_us=%d", prof_us));
        bit_ns = 10.0 * 16 * baud_div;
        fork
            // +no_tohost: the script decides the end (a firmware may also write tohost before the script is done)
            begin while (!((no_tohost ? script_done : tohost != 0) || failed)) @(posedge clk); end
            begin #(timeout_ns); $display("ERROR timeout at %0t", $time); failed = 1; end
        join_any
        #(bit_ns * 400);         // let the last line drain
        $display("TB tohost=%0d passed_line=%0d failed=%0d led=%b", tohost, passed, failed, led);
        if ((no_tohost ? 0 : tohost != 1) || !passed || failed || (script != "" && !script_done)) $fatal(1, "tb_soc_linux FAIL");
        $display("V2_PASS checks=1");
        $finish;
    end
endmodule
module tb_soc_linux; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_soc_linux_core t(); endmodule
module tb_soc_linux_m4; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000)) t(); endmodule
module tb_soc_linux_m4_mmu; GTP_GRS GRS_INST(.GRS_N(1'b1)); tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1)) t(); endmodule
module tb_soc_linux_m4_mmu_linebuf; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1)) t(); endmodule
module tb_soc_linux_m4_mmu_burst; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .Burst(1)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf_d4k; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1), .DCacheBytes(4096)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf_d4k_i32k; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf_d4k_i32k_btblr; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf_d4k_i32k_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .IMetaLutRam(1)) t(); endmodule
module tb_soc_linux_m4_mmu_burst_linebuf_d4k_i32k_btblr_imeta; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .LineBuf(1), .Burst(1), .DCacheBytes(4096), .ICacheBytes(32768), .BtbLutRam(1), .IMetaLutRam(1)) t(); endmodule
module tb_soc_linux_m4_mmu_trace; GTP_GRS GRS_INST(.GRS_N(1'b1));
    tb_soc_linux_core #(.DdrBytes(32'h40000000), .ExecBytes(32'h10000000), .Mmu(1), .Trace(1)) t(); endmodule
