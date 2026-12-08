// AXI-B1 G2-c (D4): T081 CoreMark short test through soc_cpu_domain, where bench_io now sits behind
// soc_cpu_axi_master -> soc_axi_fabric -> soc_axil_native. Derived from tb/interactive/tb_multi.sv
// (T081 tb_perf_case) without the passive performance monitor. The run is started with KEY2 (HDMI mode,
// KEY1 serial mode is masked in the SoC). Writes architectural.log in the T081 format; the gate compares
// window cycles/retired and that log's SHA256 with the T081-final record. NPU/DDR sides are idle stubs.
`timescale 1ns/1ps
module tb_soc_cpu;
    GTP_GRS GRS_INST(.GRS_N(1'b1));
    logic clk = 0; always #18.5185185 clk = ~clk;
    logic core_clk = 0; always #5.333 core_clk = ~core_clk;
    logic core_rst_n = 0, mem_ready = 0;
    logic [4:0] keys = '1;
    wire [7:0] led; wire tx, pc, hs, vs, de, scl, rstn; wire [23:0] rgb; tri1 sda;
    wire n_req, n_we; wire [15:0] n_addr; wire [31:0] n_wdata;
    logic n_gnt = 0, n_done = 0;
    wire m_awvalid, m_wvalid, m_arvalid;
    soc_cpu_domain #(.DebounceCycles(4), .LedCycles(100), .Baud(10000000), .HdmiResetCycles(20)) dut(
        .clk27_i(clk), .key_n_i(keys), .led_o(led), .uart_tx_o(tx), .hdmi_pclk_o(pc),
        .hdmi_hs_o(hs), .hdmi_vs_o(vs), .hdmi_de_o(de), .hdmi_rgb_o(rgb), .hdmi_scl_o(scl), .hdmi_sda_io(sda), .hdmi_rst_n_o(rstn),
        .core_clk_i(core_clk), .core_rst_n_i(core_rst_n), .mem_ready_i(mem_ready), .cpu_enable_i(1'b0), .npu_done_i(1'b0),
        .n_req_o(n_req), .n_we_o(n_we), .n_addr_o(n_addr), .n_wdata_o(n_wdata), .n_gnt_i(n_gnt), .n_done_i(n_done), .n_rdata_i(32'h0),
        .m_awaddr(), .m_awlen(), .m_awsize(), .m_awburst(), .m_awvalid(m_awvalid), .m_awready(1'b0),
        .m_wdata(), .m_wstrb(), .m_wlast(), .m_wvalid(m_wvalid), .m_wready(1'b0),
        .m_bresp(2'b0), .m_bvalid(1'b0), .m_bready(),
        .m_araddr(), .m_arlen(), .m_arsize(), .m_arburst(), .m_arvalid(m_arvalid), .m_arready(1'b0),
        .m_rdata(256'b0), .m_rresp(2'b0), .m_rlast(1'b0), .m_rvalid(1'b0), .m_rready());
    wire cclk = dut.clk;
    integer cycles = 0, retired = 0, arch, axi_txn = 0;
    always @(posedge cclk) begin
        cycles <= cycles + 1;
        if (dut.measuring && (de !== 0 || rstn !== 0)) $fatal(1, "timed UI activity");
        if (dut.measuring && dut.u_io.fault_o) $fatal(1, "measurement IO fault");
        if (n_req || m_awvalid || m_wvalid || m_arvalid) $fatal(1, "unexpected NPU/DDR traffic");
        if (dut.u_ss.u_router.u_axim.n_valid_i && dut.u_ss.u_router.u_axim.n_ready_o) axi_txn <= axi_txn + 1;
        for (integer k = 0; k < 2; k = k + 1) if (dut.retired[k].valid) begin
            retired = retired + 1;
            if (dut.measuring) $fdisplay(arch, "%08h %08h %08h", dut.retired[k].pc, dut.retired[k].insn, dut.retired[k].next_pc);
        end
    end
    integer report;
    initial begin
        arch = $fopen("architectural.log", "w");
        repeat (20) @(posedge core_clk); core_rst_n = 1;
        wait (dut.locked); repeat (100) @(negedge cclk);
        if (!dut.rst) $fatal(1, "CPU left reset before the DDR is ready");
        mem_ready = 1;
        repeat (50) @(negedge cclk);
        if (retired || de !== 0 || !dut.rst) $fatal(1, "no idle");
        keys[2] = 0; repeat (20) @(negedge cclk); keys = '1;
        while (!dut.result_ready && !dut.run_error && cycles < 12000000) @(negedge cclk);
        if (dut.run_error || !dut.result_ready) $fatal(1, "run failed fault=%b trap=%b cycles=%0d", dut.io_fault, dut.cpu_trap, cycles);
        if (!dut.crc_ok || dut.formal_result || dut.u_io.flags_q != 1) $fatal(1, "CRC/short qualification crc=%b flags=%0d", dut.crc_ok, dut.u_io.flags_q);
        report = $fopen("page.log", "w");
        for (integer i = 0; i < 2048; i = i + 1) begin $fwrite(report, "%c", dut.u_io.page_mem[i]); if (i % 64 == 63) $fwrite(report, "\n"); end
        $fclose(report);
        wait (dut.display_valid); wait (de);
        if (dut.display_data[63:32] !== dut.snapshot_cycles || dut.display_data[31:0] !== dut.snapshot_instructions) $fatal(1, "snapshot mismatch");
        $fclose(arch);
        $display("SOC_MEASURE cycles=%0d retired=%0d total_retired=%0d axi_transactions=%0d", dut.snapshot_cycles, dut.snapshot_instructions, retired, axi_txn);
        if (axi_txn < 100) $fatal(1, "bench_io traffic did not use the AXI path");
        $display("SOC_PASS");
        $finish;
    end
endmodule
