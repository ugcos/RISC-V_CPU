// AXI-B1 full-SoC simulation (D4 G3, G4-b, G5): soc_top (CPU + AXI fabric + NPU + arbiter) with the
// ddr_v5_model HMIC stand-in preloaded by scripts/soc/make_ddr_image.py (params + full intermediate dump,
// layers under test poisoned with 0xEE).
//   +go=1      host GO: an MBOX_GO REGWR packet over the real UART link (v5_host_link) starts the CPU
//              (soc_cpu_enable -> bench_control press[2]); +go=0 starts with KEY2.
//   +flow=g3   firmware bus-fault self-test image (NPU/soc_ctrl/DDR access faults, mcause 5/7). The TB forces
//              bench_control's trap input low for this flow only, because on the board any exception ends a
//              run in Error by design (unchanged); tohost must be 1 and the run must end in Result.
//   +flow=g5   board-flow image: tohost 1, bench_control Result, exactly one NPU interrupt, HDMI snapshot.
// Always: every byte the NPU layers must produce (expect.txt) is compared in the DDR model, the CPU's
// console line must carry the golden head FNV sums (+fnv=...), page rows 28..30 must equal expect_page.txt,
// and the CPU stack low-water must stay >= 512 B above __bss_end (+bss_end=hex).
`timescale 1ns/1ps
module tb_soc_top;
    GTP_GRS GRS_INST(.GRS_N(1'b1));
    logic free_clk = 0; always #18.5185185 free_clk = ~free_clk;
    logic ref_clk = 0; always #4 ref_clk = ~ref_clk;
    logic key0_n = 1, key1_n = 1, uart_rx = 1;
    logic [4:2] key_n = '1;
    wire [7:0] led; wire uart_tx;
    wire hpclk, hhs, hvs, hde, hscl, hrst; wire [23:0] hrgb; tri1 hsda;
    wire [3:0] dqs, dqs_n; wire [31:0] dq;
    soc_top #(.POR_CYCLES(200), .DEBOUNCE_CYCLES(4), .BLINK_CYCLES(1000), .CPU_DEBOUNCE(4), .CPU_LED_CYCLES(100),
        .CPU_BAUD(10000000), .CPU_HDMI_RESET(20), .DDR_BYTES(32'h02000000)) dut(
        .free_clk(free_clk), .ref_clk_p(ref_clk), .ref_clk_n(!ref_clk), .key0_n(key0_n), .key1_n(key1_n),
        .uart_rx(uart_rx), .led(led), .uart_tx(uart_tx),
        .mem_cs_n(), .mem_rst_n(), .mem_ck(), .mem_ck_n(), .mem_cke(), .mem_ras_n(), .mem_cas_n(), .mem_we_n(), .mem_odt(),
        .mem_a(), .mem_ba(), .mem_dqs(dqs), .mem_dqs_n(dqs_n), .mem_dq(dq), .mem_dm(),
        .key_n(key_n), .hdmi_pclk(hpclk), .hdmi_hs(hhs), .hdmi_vs(hvs), .hdmi_de(hde), .hdmi_rgb(hrgb),
        .hdmi_scl(hscl), .hdmi_sda(hsda), .hdmi_rst_n(hrst));
    wire cclk = dut.u_cpu.clk;
    wire core_clk = dut.core_clk;
    string dir, flow, fnv;
    integer go = 1, bss_end = 0, errors = 0, irqs = 0, npu_starts = 0, ddr_cpu_rd = 0, ddr_cpu_wr = 0, cpu_cycles = 0;
    integer stack_low = 32'h80007f00;
    logic [31:0] tohost = 0;
    // ---------------- monitors ----------------
    always @(posedge cclk) begin
        cpu_cycles <= cpu_cycles + 1;
        if (dut.u_cpu.u_ss.u_cpu.irq_external_i && !$past(dut.u_cpu.u_ss.u_cpu.irq_external_i)) irqs <= irqs + 1;
        if (dut.u_cpu.u_ss.u_ram.d_valid_i && dut.u_cpu.u_ss.u_ram.d_ready_o && dut.u_cpu.u_ss.u_ram.d_write_i &&
            dut.u_cpu.u_ss.u_ram.d_addr_i >= bss_end && dut.u_cpu.u_ss.u_ram.d_addr_i < 32'h80007f00 &&
            dut.u_cpu.u_ss.u_ram.d_addr_i < stack_low) stack_low <= dut.u_cpu.u_ss.u_ram.d_addr_i;
        if (dut.u_cpu.u_ss.u_ram.d_valid_i && dut.u_cpu.u_ss.u_ram.d_ready_o && dut.u_cpu.u_ss.u_ram.d_write_i &&
            dut.u_cpu.u_ss.u_ram.d_addr_i == 32'h80007ff0) tohost <= dut.u_cpu.u_ss.u_ram.d_data_i;
        if (dut.u_cpu.u_ddr.s_arvalid && dut.u_cpu.u_ddr.s_arready) ddr_cpu_rd <= ddr_cpu_rd + 1;
        if (dut.u_cpu.u_ddr.s_awvalid && dut.u_cpu.u_ddr.s_awready) ddr_cpu_wr <= ddr_cpu_wr + 1;
        if (dut.u_cpu.measuring && (dut.u_cpu.u_ddr.s_arvalid || dut.u_cpu.u_ddr.s_awvalid || dut.u_cpu.nb_req))
            $fatal(1, "SoC traffic inside the CoreMark window");
    end
    always @(posedge core_clk) if (dut.npu_start) npu_starts <= npu_starts + 1;
    // ---------------- host UART (v5proto REGWR, 919,118 baud = 102 core cycles per bit) ----------------
    function automatic logic [31:0] crc32(input logic [7:0] b [], input integer n);
        logic [31:0] c = 32'hffffffff;
        for (integer i = 0; i < n; i++) begin
            c ^= b[i];
            for (integer k = 0; k < 8; k++) c = c[0] ? (c >> 1) ^ 32'hedb88320 : c >> 1;
        end
        return ~c;
    endfunction
    task automatic uart_byte(input logic [7:0] v);
        logic [9:0] f = {1'b1, v, 1'b0};
        for (integer i = 0; i < 10; i++) begin uart_rx = f[i]; repeat (102) @(posedge core_clk); end
    endtask
    task automatic host_regwr(input logic [31:0] reg_a, input logic [31:0] val);
        logic [7:0] body [] = new[14];
        logic [31:0] c;
        body[0] = 8'h06; body[1] = 8'h01;
        for (integer i = 0; i < 4; i++) begin body[2 + i] = reg_a[8*i +: 8]; body[6 + i] = (i == 0) ? 8'd4 : 8'd0; body[10 + i] = val[8*i +: 8]; end
        c = crc32(body, 14);
        uart_byte(8'ha5); uart_byte(8'h5a);
        for (integer i = 0; i < 14; i++) uart_byte(body[i]);
        for (integer i = 0; i < 4; i++) uart_byte(c[8*i +: 8]);
    endtask
    // ---------------- checks ----------------
    task automatic check_ddr();
        integer fd, n = 0, bad = 0; logic [31:0] ln, m; logic [255:0] d, got;
        fd = $fopen({dir, "/expect.txt"}, "r");
        if (fd == 0) $fatal(1, "no expect.txt");
        while ($fscanf(fd, "%h %h %h\n", ln, d, m) == 3) begin
            got = dut.I_ips_ddr_top.mem[ln];
            for (integer b = 0; b < 32; b++) if (m[b] && got[8*b +: 8] !== d[8*b +: 8]) begin
                if (bad < 5) $display("DDR_MISMATCH line=%h byte=%0d got=%h exp=%h", ln, b, got[8*b +: 8], d[8*b +: 8]);
                bad++;
            end
            n++;
        end
        $fclose(fd);
        $display("SOC_DDR_COMPARE lines=%0d bad_bytes=%0d", n, bad);
        if (bad || n == 0) errors++;
    endtask
    function automatic string report_text();
        string s = "";
        for (integer i = 0; i < dut.u_cpu.u_io.report_length_q; i++) s = {s, string'(dut.u_cpu.u_io.report_mem[i])};
        return s;
    endfunction
    function automatic integer has(input string hay, input string needle);
        for (integer i = 0; i + needle.len() <= hay.len(); i++) if (hay.substr(i, i + needle.len() - 1) == needle) return 1;
        return 0;
    endfunction
    task automatic check_page();
        integer fd; string line, row;
        fd = $fopen({dir, "/expect_page.txt"}, "r");
        if (fd == 0) $fatal(1, "no expect_page.txt");
        for (integer r = 28; r <= 30; r++) begin
            void'($fgets(line, fd));
            if (line.len() && line.getc(line.len() - 1) == "\n") line = line.substr(0, line.len() - 2);
            row = "";
            for (integer c = 0; c < line.len(); c++) row = {row, string'(dut.u_cpu.u_io.page_mem[r * 64 + c])};
            if (row != line) begin $display("PAGE_MISMATCH row %0d got '%s' exp '%s'", r, row, line); errors++; end
        end
        $fclose(fd);
    endtask
    initial begin
        string rep;
        if (!$value$plusargs("dir=%s", dir)) dir = ".";
        if (!$value$plusargs("flow=%s", flow)) flow = "g5";
        if (!$value$plusargs("fnv=%s", fnv)) fnv = "";
        if (!$value$plusargs("go=%d", go)) go = 1;
        if (!$value$plusargs("bss_end=%h", bss_end)) $fatal(1, "+bss_end required");
        if (flow == "g3") force dut.u_cpu.u_control.trap_i = 1'b0;
        #1 $readmemh({dir, "/ddr.hex"}, dut.I_ips_ddr_top.mem);
        wait (dut.memory_ready);
        repeat (200) @(posedge cclk);
        if (!dut.u_cpu.rst) $fatal(1, "CPU out of reset before host GO");
        if (go) host_regwr(32'h120, 32'h8000_0000 | (127 << 16) | 138);
        else begin key_n[2] = 0; repeat (40) @(posedge cclk); key_n[2] = 1; end
        fork
            begin
                wait (dut.u_cpu.result_ready || dut.u_cpu.run_error);
            end
            begin repeat (40000000) @(posedge cclk); $fatal(1, "SOC_TIMEOUT cpu_cycles=%0d", cpu_cycles); end
        join_any
        disable fork;
        repeat (100) @(posedge cclk);
        rep = report_text();
        $display("SOC_CONSOLE_BEGIN\n%s\nSOC_CONSOLE_END", rep);
        if (!has(rep, "SOC_NPU first=127 stop=138")) begin $display("NO_SOC_NPU_LINE"); errors++; end
        if (fnv != "" && !has(rep, fnv)) begin $display("FNV_MISMATCH expect %s", fnv); errors++; end
        if (!has(rep, "crc_ok=1")) begin $display("COREMARK_CRC"); errors++; end
        check_ddr();
        check_page();
        if (npu_starts != 1) begin $display("NPU_STARTS %0d", npu_starts); errors++; end
        if (irqs != 1) begin $display("IRQ_COUNT %0d", irqs); errors++; end
        if (ddr_cpu_rd < 500) begin $display("CPU_DDR_READS %0d", ddr_cpu_rd); errors++; end
        if (stack_low - bss_end < 512) begin $display("STACK_GUARD low=%h bss_end=%h", stack_low, bss_end); errors++; end
        if (flow == "g5") begin
            if (!dut.u_cpu.result_ready || dut.u_cpu.run_error) begin $display("BENCH_NOT_RESULT"); errors++; end
            wait (dut.u_cpu.display_valid);
        end else if (dut.u_cpu.run_error) begin $display("G3_ERROR_STATE"); errors++; end
        if (tohost !== 1) begin $display("TOHOST %0d", tohost); errors++; end
        $display("SOC_STATS flow=%s cpu_cycles=%0d irqs=%0d npu_starts=%0d cpu_ddr_rd=%0d cpu_ddr_wr=%0d stack_low=%h bss_end=%h stack_bytes=%0d model_rd=%0d model_wr=%0d rready_viol=%0d",
            flow, cpu_cycles, irqs, npu_starts, ddr_cpu_rd, ddr_cpu_wr, stack_low, bss_end, 32'h80007f00 - stack_low,
            dut.I_ips_ddr_top.rd_beats, dut.I_ips_ddr_top.wr_beats, dut.I_ips_ddr_top.rready_viol);
        if (errors || dut.I_ips_ddr_top.rready_viol) $fatal(1, "SOC_FAIL errors=%0d", errors);
        $display("SOC_PASS flow=%s", flow);
        $finish;
    end
endmodule
