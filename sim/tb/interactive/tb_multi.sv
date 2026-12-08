// T077 combo copy (+IBytesP; ILatencyP unused by the combo top) of T076 perf-harness copy of DP-monitor1/tb.sv: DBypassP parameter, watchdogs 1.5M->12M cycles / 20ms->200ms; tops in top_*.sv
`timescale 1ns/1ps
module tb_interactive #(parameter bit CacheEnable=1, DBypassP=0, parameter integer IBytesP=4096, ILatencyP=0);
    GTP_GRS GRS_INST(.GRS_N(1'b1));
    logic clk=0;always #18.5185185 clk=~clk;
    logic [4:0] keys='1;
    wire [7:0] led;wire tx,pc,hs,vs,de,scl,rstn;wire [23:0] rgb;tri1 sda;
    interactive_top #(.CACHE_ENABLE(CacheEnable),.DBYPASS(DBypassP),.IBYTES(IBytesP),.DebounceCycles(4),.LedCycles(100),.Baud(10000000),.HdmiResetCycles(20)) dut(
        .clk27_i(clk),.key_n_i(keys),.led_o(led),.uart_tx_o(tx),.hdmi_pclk_o(pc),
        .hdmi_hs_o(hs),.hdmi_vs_o(vs),.hdmi_de_o(de),.hdmi_rgb_o(rgb),.hdmi_scl_o(scl),.hdmi_sda_io(sda),.hdmi_rst_n_o(rstn));
    integer early_loads=0, early_stores=0, delayed_lane1=0;
    always @(posedge dut.clk) if(!dut.rst) begin
        if(dut.u_cpu.ex_q[0].valid && dut.u_cpu.ex_q[1].valid &&
           !dut.u_cpu.ex_operands_ready[1] && dut.u_cpu.ex_a_ready[1] && dut.u_cpu.ex_b_ready[1])
            delayed_lane1++;
        if(dut.u_cpu.l_valid && dut.u_cpu.l_ready && dut.u_cpu.ex_q[0].valid &&
           dut.u_cpu.l_request.owner==dut.u_cpu.ex_q[0].owner) begin
            if(!dut.u_cpu.ex_move) $fatal(1,"EARLY_EX_LAUNCH_WITHOUT_MOVE");
            if(dut.u_cpu.l_request.dec.kind==cpu_types_pkg::KindLoad) early_loads++;
            else early_stores++;
        end
    end
    integer mode=0,cycles=0,retired=0,fd,report,console,arch;
    initial arch=$fopen("architectural.log","w");
    logic [7:0] rx;
    initial begin
        console=$fopen("console.log","w");
        forever begin
            @(negedge tx);
            repeat(15) @(posedge dut.clk);#1;
            for(integer b=0;b<8;b=b+1) begin
                rx[b]=tx;
                repeat(10) @(posedge dut.clk);#1;
            end
            if(tx!==1) $fatal(1,"UART stop");
            $fwrite(console,"%c",rx);
        end
    end
    always @(posedge dut.clk) begin
        cycles<=cycles+1;
        if(cycles%100000==0) $display("T068_PROGRESS ticks=%0d retired=%0d active=%b window=%b result=%b",cycles,retired,dut.measuring,dut.u_io.window_done_q,dut.result_ready);
        if(dut.measuring && (tx!==1 || de!==0 || rstn!==0)) $fatal(1,"timed UI activity");
        if(dut.measuring && dut.u_io.fault_o) $fatal(1,"measurement IO fault");
        if(dut.ram_valid && dut.io_valid) $fatal(1,"two response identities");
        for(integer k=0;k<2;k=k+1) if(dut.retired[k].valid) begin
            retired=retired+1;
            if(dut.measuring) begin $fwrite(fd,"%h\n",dut.retired[k]); $fdisplay(arch,"%08h %08h %08h",dut.retired[k].pc,dut.retired[k].insn,dut.retired[k].next_pc); end
        end
    end
    initial begin
        if($value$plusargs("mode=%d",mode)) begin end
        fd=$fopen("retire-full.log","w");
        wait(dut.locked);repeat(100) @(negedge dut.clk);
        if(retired || tx!==1 || de!==0 || !dut.rst) $fatal(1,"no idle");
        keys[mode==0?1:2]=0;repeat(20) @(negedge dut.clk);keys='1;
        while(!dut.result_ready && !dut.run_error && cycles<12000000) @(negedge dut.clk);
        if(dut.run_error || !dut.result_ready) $fatal(1,"run failed fault=%b trap=%b cycles=%d counts=%d/%d window=%b software=%d",dut.io_fault,dut.cpu_trap,cycles,dut.snapshot_cycles,dut.snapshot_instructions,dut.u_io.window_done_q,dut.u_io.software_ticks_q);
        if(!dut.crc_ok || dut.formal_result || dut.u_io.flags_q!=1) $fatal(1,"CRC/short qualification crc=%b flags=%d",dut.crc_ok,dut.u_io.flags_q);
        report=$fopen("report.log","w");
        for(integer i=0;i<dut.u_io.report_length_q;i=i+1) $fwrite(report,"%c",dut.u_io.report_mem[i]);
        $fclose(report);
        report=$fopen("page.log","w");
        for(integer i=0;i<2048;i=i+1) begin $fwrite(report,"%c",dut.u_io.page_mem[i]);if(i%64==63)$fwrite(report,"\n");end
        $fclose(report);
        if(mode==0) begin
            wait(dut.u_io.report_read_q==dut.u_io.report_length_q);wait(dut.u_uart.ready_o);
            repeat(20) @(negedge dut.clk);
        end else begin
            wait(dut.display_valid);wait(de);if(tx!==1) $fatal(1,"HDMI mode UART activity");
            if(dut.display_data[63:32]!==dut.snapshot_cycles || dut.display_data[31:0]!==dut.snapshot_instructions) $fatal(1,"snapshot mismatch");
        end
        $fclose(console);$fclose(fd);$fclose(arch);
        $display("T068_MEASURE cycles=%0d retired=%0d total_retired=%0d mode=%0d",dut.snapshot_cycles,dut.snapshot_instructions,retired,mode);
        $display("REPAIR_COVER early_loads=%0d early_stores=%0d delayed_lane1=%0d",early_loads,early_stores,delayed_lane1);
        if(!early_loads || !early_stores || !delayed_lane1) $fatal(1,"missing repair coverage");
        $display("V2_PASS checks=%0d",retired+10);$finish;
    end
    if(CacheEnable) begin : counter_monitor
        final $display("CACHE_COUNTERS ihits=%0d imisses=%0d dhits=%0d dmisses=%0d ifills=%0d dfills=%0d iactive=%0d dactive=%0d",
            dut.u_cache.u_native.gen_cache.ihits,dut.u_cache.u_native.gen_cache.imisses,dut.u_cache.u_native.gen_cache.dhits,dut.u_cache.u_native.gen_cache.dmisses,
            dut.u_cache.u_native.gen_cache.ifills,dut.u_cache.u_native.gen_cache.dfills,dut.u_cache.u_native.gen_cache.iactive,dut.u_cache.u_native.gen_cache.dactive);
    end
    initial begin #200000000;$fatal(1,"integration timeout");end
endmodule

