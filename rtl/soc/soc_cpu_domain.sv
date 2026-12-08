// AXI-B1 CPU clock domain (D1 section 2). Derived from rtl/interactive/interactive_top.sv (T081-final):
// same PLLs, keys, bench_control, bench_io, HDMI dashboard; the CPU subsystem now reaches bench_io,
// the NPU control bridge, soc_ctrl and the shared-DDR bridge through soc_axi_fabric.
// SoC changes (D3 section 3/4): KEY1 (serial mode) masked, host GO from the NPU starts an HDMI-mode run
// like KEY2, the CPU stays in reset until the DDR is ready, interrupts are not run errors.
module soc_cpu_domain #(
    parameter bit CACHE_ENABLE = 1,
    parameter InitLow = "ram-low.hex", InitHigh = "ram-high.hex",
    parameter integer DebounceCycles = 1000000,
    parameter integer LedCycles = 10000000,
    parameter integer Baud = 115200,
    parameter integer HdmiResetCycles = 520000,
    parameter logic [31:0] DdrBytes = 32'h40000000
) (
    input wire clk27_i,
    input wire [4:0] key_n_i,
    output wire [7:0] led_o,
    output wire uart_tx_o,
    output wire hdmi_pclk_o,
    output wire hdmi_hs_o, hdmi_vs_o, hdmi_de_o,
    output wire [23:0] hdmi_rgb_o,
    output wire hdmi_scl_o,
    inout wire hdmi_sda_io,
    output wire hdmi_rst_n_o,
    // NPU / DDR (core clock) side
    input wire core_clk_i, core_rst_n_i,
    input wire mem_ready_i,      // level, core domain
    input wire cpu_enable_i,     // one-cycle pulse, core domain (host wrote MBOX_GO)
    input wire npu_done_i,       // one-cycle pulse, core domain
    output wire n_req_o, n_we_o, output wire [15:0] n_addr_o, output wire [31:0] n_wdata_o,
    input wire n_gnt_i, n_done_i, input wire [31:0] n_rdata_i,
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
    import cpu_types_pkg::*;
    wire clk, locked, pixel_clk, pixel_locked, config_clk, config_locked;
    pango_clock100 u_clock (.clk_i(clk27_i), .rst_i(1'b0), .clk_o(clk), .locked_o(locked));
    ui_clock #(.Pixel(1)) u_pixel (.clk_i(clk27_i), .rst_i(1'b0), .clk_o(pixel_clk), .locked_o(pixel_locked));
    ui_clock #(.Pixel(0)) u_config (.clk_i(clk27_i), .rst_i(1'b0), .clk_o(config_clk), .locked_o(config_locked));
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] cold_q = 3'b111;
    always_ff @(posedge clk or negedge locked) begin
        if (!locked) cold_q <= '1;
        else cold_q <= {cold_q[1:0], 1'b0};
    end
    wire cold_reset = cold_q[2];
    // ---------------- core -> cpu single-bit crossings ----------------
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [1:0] mem_ready_q;
    always_ff @(posedge clk) begin
        if (cold_reset) mem_ready_q <= 0;
        else mem_ready_q <= {mem_ready_q[0], mem_ready_i};
    end
    wire mem_ready_sync = mem_ready_q[1];
    wire press_npu, npu_done_c;
    soc_pulse_cdc u_go_cdc (.src_clk_i(core_clk_i), .src_rst_n_i(core_rst_n_i), .pulse_i(cpu_enable_i),
        .dst_clk_i(clk), .dst_rst_i(cold_reset), .pulse_o(press_npu));
    soc_pulse_cdc u_done_cdc (.src_clk_i(core_clk_i), .src_rst_n_i(core_rst_n_i), .pulse_i(npu_done_i),
        .dst_clk_i(clk), .dst_rst_i(cold_reset), .pulse_o(npu_done_c));
    // ---------------- run control ----------------
    wire [4:0] press;
    wire cache_drained;
    wire clear, reset_request, quiesce, quiet, running, result_ready, hdmi_mode, run_error;
    wire committed, io_fault, crc_ok, formal_result, measuring, cpu_trap;
    wire [31:0] trap_cause;
    wire display_ack;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic config_idle_meta_q, config_idle_sync_q;
    wire uart_ready, uart_valid;
    board_keys #(.DebounceCycles(DebounceCycles)) u_keys (
        .clk_i(clk), .rst_i(cold_reset), .key_n_i(key_n_i), .press_o(press));
    wire [4:0] press_soc = {press[4:3], press[2] || press_npu, 1'b0, press[0]};
    bench_control #(.LedCycles(LedCycles)) u_control (
        .clk_i(clk), .rst_i(cold_reset), .press_i(press_soc), .committed_i(committed),
        .quiet_i(quiet && cache_drained), .trap_i(cpu_trap && !trap_cause[31]), .fault_i(io_fault),
        .can_start_i(hdmi_mode || (!uart_valid && uart_ready)), .clear_o(clear),
        .cpu_reset_o(reset_request), .quiesce_o(quiesce), .running_o(running),
        .result_o(result_ready), .hdmi_mode_o(hdmi_mode), .error_o(run_error), .led_o(led_o));
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] cpu_reset_q;
    always_ff @(posedge clk or posedge cold_reset) begin
        if (cold_reset) cpu_reset_q <= '1;
        else if (reset_request || display_ack || !config_idle_sync_q || !mem_ready_sync) cpu_reset_q <= '1;
        else cpu_reset_q <= {cpu_reset_q[1:0], 1'b0};
    end
    wire rst = cpu_reset_q[2];
    // ---------------- CPU subsystem and AXI fabric ----------------
    wire retirement_t retired [2];
    wire irq_external;
    wire [3:0] c_awid, c_bid, c_arid, c_rid;
    wire [31:0] c_awaddr, c_wdata, c_araddr, c_rdata;
    wire [7:0] c_awlen, c_arlen;
    wire [2:0] c_awsize, c_arsize;
    wire [1:0] c_awburst, c_arburst, c_bresp, c_rresp;
    wire [3:0] c_wstrb;
    wire c_awvalid, c_awready, c_wlast, c_wvalid, c_wready, c_bvalid, c_bready;
    wire c_arvalid, c_arready, c_rlast, c_rvalid, c_rready;
    cpu_subsys #(.InitLow(InitLow), .InitHigh(InitHigh), .CACHE_ENABLE(CACHE_ENABLE)) u_ss (
        .clk_i(clk), .rst_i(rst), .quiesce_i(quiesce), .irq_external_i(irq_external),
        .irq_software_i(1'b0), .irq_timer_i(1'b0), .time_i(64'd0),
        .quiescent_o(quiet), .cache_drained_o(cache_drained), .trap_o(cpu_trap), .trap_cause_o(trap_cause),
        .retire_o(retired),
        .m_awid(c_awid), .m_awaddr(c_awaddr), .m_awlen(c_awlen), .m_awsize(c_awsize), .m_awburst(c_awburst),
        .m_awvalid(c_awvalid), .m_awready(c_awready),
        .m_wdata(c_wdata), .m_wstrb(c_wstrb), .m_wlast(c_wlast), .m_wvalid(c_wvalid), .m_wready(c_wready),
        .m_bid(c_bid), .m_bresp(c_bresp), .m_bvalid(c_bvalid), .m_bready(c_bready),
        .m_arid(c_arid), .m_araddr(c_araddr), .m_arlen(c_arlen), .m_arsize(c_arsize), .m_arburst(c_arburst),
        .m_arvalid(c_arvalid), .m_arready(c_arready),
        .m_rid(c_rid), .m_rdata(c_rdata), .m_rresp(c_rresp), .m_rlast(c_rlast), .m_rvalid(c_rvalid), .m_rready(c_rready));
    wire [95:0] l_awaddr, l_wdata, l_araddr, l_rdata;
    wire [11:0] l_wstrb;
    wire [5:0] l_bresp, l_rresp;
    wire [2:0] l_awvalid, l_awready, l_wvalid, l_wready, l_bvalid, l_bready, l_arvalid, l_arready, l_rvalid, l_rready;
    wire [3:0] d_awid, d_bid, d_arid, d_rid;
    wire [31:0] d_awaddr, d_wdata, d_araddr, d_rdata;
    wire [7:0] d_awlen, d_arlen;
    wire [2:0] d_awsize, d_arsize;
    wire [1:0] d_awburst, d_arburst, d_bresp, d_rresp;
    wire [3:0] d_wstrb;
    wire d_awvalid, d_awready, d_wlast, d_wvalid, d_wready, d_bvalid, d_bready;
    wire d_arvalid, d_arready, d_rlast, d_rvalid, d_rready;
    soc_axi_fabric u_fab (
        .clk_i(clk), .rst_i(rst),
        .s_awid(c_awid), .s_awaddr(c_awaddr), .s_awlen(c_awlen), .s_awsize(c_awsize), .s_awburst(c_awburst),
        .s_awvalid(c_awvalid), .s_awready(c_awready),
        .s_wdata(c_wdata), .s_wstrb(c_wstrb), .s_wlast(c_wlast), .s_wvalid(c_wvalid), .s_wready(c_wready),
        .s_bid(c_bid), .s_bresp(c_bresp), .s_bvalid(c_bvalid), .s_bready(c_bready),
        .s_arid(c_arid), .s_araddr(c_araddr), .s_arlen(c_arlen), .s_arsize(c_arsize), .s_arburst(c_arburst),
        .s_arvalid(c_arvalid), .s_arready(c_arready),
        .s_rid(c_rid), .s_rdata(c_rdata), .s_rresp(c_rresp), .s_rlast(c_rlast), .s_rvalid(c_rvalid), .s_rready(c_rready),
        .l_awaddr(l_awaddr), .l_awvalid(l_awvalid), .l_awready(l_awready),
        .l_wdata(l_wdata), .l_wstrb(l_wstrb), .l_wvalid(l_wvalid), .l_wready(l_wready),
        .l_bresp(l_bresp), .l_bvalid(l_bvalid), .l_bready(l_bready),
        .l_araddr(l_araddr), .l_arvalid(l_arvalid), .l_arready(l_arready),
        .l_rdata(l_rdata), .l_rresp(l_rresp), .l_rvalid(l_rvalid), .l_rready(l_rready),
        .d_awid(d_awid), .d_awaddr(d_awaddr), .d_awlen(d_awlen), .d_awsize(d_awsize), .d_awburst(d_awburst),
        .d_awvalid(d_awvalid), .d_awready(d_awready),
        .d_wdata(d_wdata), .d_wstrb(d_wstrb), .d_wlast(d_wlast), .d_wvalid(d_wvalid), .d_wready(d_wready),
        .d_bid(d_bid), .d_bresp(d_bresp), .d_bvalid(d_bvalid), .d_bready(d_bready),
        .d_arid(d_arid), .d_araddr(d_araddr), .d_arlen(d_arlen), .d_arsize(d_arsize), .d_arburst(d_arburst),
        .d_arvalid(d_arvalid), .d_arready(d_arready),
        .d_rid(d_rid), .d_rdata(d_rdata), .d_rresp(d_rresp), .d_rlast(d_rlast), .d_rvalid(d_rvalid), .d_rready(d_rready));
    // ---------------- L0: bench_io behind AXI4-Lite ----------------
    wire io_req, io_ready, io_write, io_valid, io_rsp_ready, io_error;
    wire [31:0] io_addr, io_wdata, io_data;
    wire [3:0] io_mask;
    wire [2:0] io_owner_req, io_owner;
    soc_axil_native u_bench_s (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[31:0]), .s_awvalid(l_awvalid[0]), .s_awready(l_awready[0]),
        .s_wdata(l_wdata[31:0]), .s_wstrb(l_wstrb[3:0]), .s_wvalid(l_wvalid[0]), .s_wready(l_wready[0]),
        .s_bresp(l_bresp[1:0]), .s_bvalid(l_bvalid[0]), .s_bready(l_bready[0]),
        .s_araddr(l_araddr[31:0]), .s_arvalid(l_arvalid[0]), .s_arready(l_arready[0]),
        .s_rdata(l_rdata[31:0]), .s_rresp(l_rresp[1:0]), .s_rvalid(l_rvalid[0]), .s_rready(l_rready[0]),
        .n_valid_o(io_req), .n_ready_i(io_ready), .n_addr_o(io_addr), .n_data_o(io_wdata),
        .n_write_o(io_write), .n_mask_o(io_mask), .n_owner_o(io_owner_req),
        .n_valid_i(io_valid), .n_ready_o(io_rsp_ready), .n_data_i(io_data), .n_error_i(io_error));
    wire [7:0] uart_data;
    wire [10:0] page_address;
    wire [7:0] page_data;
    wire [31:0] snapshot_cycles, snapshot_instructions;
    bench_io u_io (
        .clk_i(clk), .rst_i(cold_reset || clear), .running_i(running), .hdmi_mode_i(hdmi_mode),
        .release_uart_i((result_ready || run_error) && !hdmi_mode), .failed_i(run_error), .snapshot_busy_i(display_ack), .retire_i(retired),
        .valid_i(io_req), .write_i(io_write), .ready_o(io_ready),
        .address_i(io_addr), .data_i(io_wdata), .mask_i(io_mask), .owner_i(io_owner_req),
        .valid_o(io_valid), .ready_i(io_rsp_ready), .data_o(io_data), .error_o(io_error), .owner_o(io_owner),
        .committed_o(committed), .fault_o(io_fault), .crc_ok_o(crc_ok), .formal_o(formal_result),
        .measured_o(measuring), .cycles_o(snapshot_cycles), .instructions_o(snapshot_instructions),
        .uart_ready_i(uart_ready), .uart_valid_o(uart_valid), .uart_data_o(uart_data),
        .pixel_clk_i(pixel_clk), .page_address_i(page_address), .page_data_o(page_data));
    uart_tx #(.ClockHz(100000000), .Baud(Baud)) u_uart (
        .clk_i(clk), .rst_i(cold_reset || clear), .valid_i(uart_valid), .ready_o(uart_ready),
        .data_i(uart_data), .tx_o(uart_tx_o));
    // ---------------- L1: NPU control through the unmodified v5_soc_bridge CDC ----------------
    wire nb_req, nb_ready, nb_write, nb_valid, nb_rsp_ready, nb_error;
    wire [31:0] nb_addr, nb_wdata, nb_data;
    wire [3:0] nb_mask;
    wire [2:0] nb_owner_req, nb_owner;
    soc_axil_native u_npu_s (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[63:32]), .s_awvalid(l_awvalid[1]), .s_awready(l_awready[1]),
        .s_wdata(l_wdata[63:32]), .s_wstrb(l_wstrb[7:4]), .s_wvalid(l_wvalid[1]), .s_wready(l_wready[1]),
        .s_bresp(l_bresp[3:2]), .s_bvalid(l_bvalid[1]), .s_bready(l_bready[1]),
        .s_araddr(l_araddr[63:32]), .s_arvalid(l_arvalid[1]), .s_arready(l_arready[1]),
        .s_rdata(l_rdata[63:32]), .s_rresp(l_rresp[3:2]), .s_rvalid(l_rvalid[1]), .s_rready(l_rready[1]),
        .n_valid_o(nb_req), .n_ready_i(nb_ready), .n_addr_o(nb_addr), .n_data_o(nb_wdata),
        .n_write_o(nb_write), .n_mask_o(nb_mask), .n_owner_o(nb_owner_req),
        .n_valid_i(nb_valid), .n_ready_o(nb_rsp_ready), .n_data_i(nb_data), .n_error_i(nb_error));
    v5_soc_bridge #(.WIN_BASE(32'h40002000), .WIN_LIMIT(32'h4000B000)) u_bridge (
        .clk_c(clk), .rst_c(rst),
        .req_valid(nb_req), .req_ready(nb_ready), .req_addr(nb_addr), .req_data(nb_wdata), .req_write(nb_write),
        .req_mask(nb_mask), .req_owner(nb_owner_req),
        .rsp_valid(nb_valid), .rsp_ready(nb_rsp_ready), .rsp_data(nb_data), .rsp_error(nb_error),
        .rsp_owner(nb_owner), .busy(),
        .clk_n(core_clk_i), .rst_n_n(core_rst_n_i),
        .n_req(n_req_o), .n_we(n_we_o), .n_addr(n_addr_o), .n_wdata(n_wdata_o),
        .n_gnt(n_gnt_i), .n_done(n_done_i), .n_rdata(n_rdata_i));
    // ---------------- L2: soc_ctrl ----------------
    soc_ctrl #(.DdrBase(32'hc0000000), .DdrBytes(DdrBytes)) u_ctrl (.clk_i(clk), .rst_i(rst),
        .s_awaddr(l_awaddr[95:64]), .s_awvalid(l_awvalid[2]), .s_awready(l_awready[2]),
        .s_wdata(l_wdata[95:64]), .s_wstrb(l_wstrb[11:8]), .s_wvalid(l_wvalid[2]), .s_wready(l_wready[2]),
        .s_bresp(l_bresp[5:4]), .s_bvalid(l_bvalid[2]), .s_bready(l_bready[2]),
        .s_araddr(l_araddr[95:64]), .s_arvalid(l_arvalid[2]), .s_arready(l_arready[2]),
        .s_rdata(l_rdata[95:64]), .s_rresp(l_rresp[5:4]), .s_rvalid(l_rvalid[2]), .s_rready(l_rready[2]),
        .npu_done_i(npu_done_c), .ddr_ready_i(mem_ready_sync), .irq_o(irq_external));
    // ---------------- shared DDR window ----------------
    soc_ddr_bridge #(.Base(32'hc0000000), .DdrBytes(DdrBytes)) u_ddr (
        .clk_c(clk), .rst_c(rst),
        .s_awid(d_awid), .s_awaddr(d_awaddr), .s_awlen(d_awlen), .s_awsize(d_awsize), .s_awburst(d_awburst),
        .s_awvalid(d_awvalid), .s_awready(d_awready),
        .s_wdata(d_wdata), .s_wstrb(d_wstrb), .s_wlast(d_wlast), .s_wvalid(d_wvalid), .s_wready(d_wready),
        .s_bid(d_bid), .s_bresp(d_bresp), .s_bvalid(d_bvalid), .s_bready(d_bready),
        .s_arid(d_arid), .s_araddr(d_araddr), .s_arlen(d_arlen), .s_arsize(d_arsize), .s_arburst(d_arburst),
        .s_arvalid(d_arvalid), .s_arready(d_arready),
        .s_rid(d_rid), .s_rdata(d_rdata), .s_rresp(d_rresp), .s_rlast(d_rlast), .s_rvalid(d_rvalid), .s_rready(d_rready),
        .clk_n(core_clk_i), .rst_n_n(core_rst_n_i), .mem_ready_n(mem_ready_i),
        .m_awaddr(m_awaddr), .m_awlen(m_awlen), .m_awsize(m_awsize), .m_awburst(m_awburst),
        .m_awvalid(m_awvalid), .m_awready(m_awready),
        .m_wdata(m_wdata), .m_wstrb(m_wstrb), .m_wlast(m_wlast), .m_wvalid(m_wvalid), .m_wready(m_wready),
        .m_bresp(m_bresp), .m_bvalid(m_bvalid), .m_bready(m_bready),
        .m_araddr(m_araddr), .m_arlen(m_arlen), .m_arsize(m_arsize), .m_arburst(m_arburst),
        .m_arvalid(m_arvalid), .m_arready(m_arready),
        .m_rdata(m_rdata), .m_rresp(m_rresp), .m_rlast(m_rlast), .m_rvalid(m_rvalid), .m_rready(m_rready));
    // ---------------- HDMI dashboard (unchanged from interactive_top) ----------------
    wire display_request = (result_ready || run_error) && hdmi_mode;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic pixel_enable_meta_q, pixel_enable_q;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] pixel_reset_q;
    always_ff @(posedge pixel_clk or negedge pixel_locked) begin
        if (!pixel_locked) begin
            pixel_enable_meta_q <= 0;
            pixel_enable_q <= 0;
            pixel_reset_q <= '1;
        end else begin
            pixel_enable_meta_q <= display_request;
            pixel_enable_q <= pixel_enable_meta_q;
            if (!pixel_enable_q) pixel_reset_q <= '1;
            else pixel_reset_q <= {pixel_reset_q[1:0], 1'b0};
        end
    end
    wire [66:0] display_data;
    wire display_valid;
    snapshot_cdc #(.Width(67)) u_snapshot (
        .src_clk_i(clk), .src_rst_i(cold_reset), .request_i(display_request),
        .data_i({run_error, formal_result, crc_ok, run_error ? 32'b0 : snapshot_cycles, run_error ? 32'b0 : snapshot_instructions}), .acknowledged_o(display_ack),
        .dst_clk_i(pixel_clk), .dst_rst_i(pixel_reset_q[2]), .valid_o(display_valid), .data_o(display_data));
    dashboard_video u_video (
        .clk_i(pixel_clk), .rst_i(pixel_reset_q[2]), .enable_i(display_valid),
        .crc_ok_i(display_data[64]), .formal_i(display_data[65]), .failed_i(display_data[66]),
        .page_address_o(page_address), .page_data_i(page_data),
        .hs_o(hdmi_hs_o), .vs_o(hdmi_vs_o), .de_o(hdmi_de_o), .rgb_o(hdmi_rgb_o));
    assign hdmi_pclk_o = ~pixel_clk;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic config_enable_meta_q, config_enable_q;
    logic [19:0] config_count_q;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] config_reset_q;
    always_ff @(posedge config_clk or negedge config_locked) begin
        if (!config_locked) begin
            config_enable_meta_q <= 0;
            config_enable_q <= 0;
            config_count_q <= 0;
            config_reset_q <= '1;
        end else begin
            config_enable_meta_q <= display_request;
            config_enable_q <= config_enable_meta_q;
            if (!config_enable_q) begin
                config_count_q <= 0;
                config_reset_q <= '1;
            end else begin
                if (config_count_q < HdmiResetCycles) config_count_q <= config_count_q + 1'b1;
                config_reset_q <= {config_reset_q[1:0], config_count_q < HdmiResetCycles};
            end
        end
    end
    always_ff @(posedge clk) begin
        if (cold_reset) begin
            config_idle_meta_q <= 0;
            config_idle_sync_q <= 0;
        end else begin
            config_idle_meta_q <= config_reset_q[2] && !config_enable_q;
            config_idle_sync_q <= config_idle_meta_q;
        end
    end
    wire hdmi_initialized;
    assign hdmi_rst_n_o = !config_reset_q[2];
    hdmi_tx_init u_hdmi (.config_clk(config_clk), .reset_n(hdmi_rst_n_o),
        .initialized(hdmi_initialized), .scl(hdmi_scl_o), .sda(hdmi_sda_io));
endmodule

// Toggle crossing for one-cycle event pulses between the similar 93.75 / 100 MHz clocks (D3 section 6).
module soc_pulse_cdc (
    input wire src_clk_i, src_rst_n_i, pulse_i,
    input wire dst_clk_i, dst_rst_i,
    output wire pulse_o
);
    logic toggle_q;
    always_ff @(posedge src_clk_i or negedge src_rst_n_i) begin
        if (!src_rst_n_i) toggle_q <= 0;
        else if (pulse_i) toggle_q <= !toggle_q;
    end
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] sync_q;
    always_ff @(posedge dst_clk_i) begin
        if (dst_rst_i) sync_q <= {3{toggle_q}};
        else sync_q <= {sync_q[1:0], toggle_q};
    end
    assign pulse_o = sync_q[2] != sync_q[1];
endmodule
