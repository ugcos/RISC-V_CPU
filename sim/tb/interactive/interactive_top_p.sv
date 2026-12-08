// T077 combo harness: 20261021-store-buffer/perf/interactive_top_p.sv + BtbEntries 64 + IBYTES parameter.
module interactive_top #(
    parameter bit CACHE_ENABLE = 1,
    parameter integer IBYTES = 4096, // T077: ICache capacity
    parameter bit DBYPASS = 0, // T076 perf harness: ICache-only ablation (D straight to backing RAM)
    parameter InitLow = "ram-low.hex", InitHigh = "ram-high.hex",
    parameter integer DebounceCycles = 1000000,
    parameter integer LedCycles = 10000000,
    parameter integer Baud = 115200,
    parameter integer HdmiResetCycles = 520000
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
    output wire hdmi_rst_n_o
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
    wire [4:0] press;
    wire clear, reset_request, quiesce, quiet, running, result_ready, hdmi_mode, run_error;
    wire cache_drained; // T077: memory-side store buffer drained
    wire committed, io_fault, crc_ok, formal_result, measuring, cpu_trap;
    wire display_ack;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic config_idle_meta_q, config_idle_sync_q;
    wire uart_ready, uart_valid;
    board_keys #(.DebounceCycles(DebounceCycles)) u_keys (
        .clk_i(clk), .rst_i(cold_reset), .key_n_i(key_n_i), .press_o(press));
    bench_control #(.LedCycles(LedCycles)) u_control (
        .clk_i(clk), .rst_i(cold_reset), .press_i(press), .committed_i(committed),
        .quiet_i(quiet && cache_drained), .trap_i(cpu_trap), .fault_i(io_fault),
        .can_start_i(hdmi_mode || (!uart_valid && uart_ready)), .clear_o(clear),
        .cpu_reset_o(reset_request), .quiesce_o(quiesce), .running_o(running),
        .result_o(result_ready), .hdmi_mode_o(hdmi_mode), .error_o(run_error), .led_o(led_o));
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] cpu_reset_q;
    always_ff @(posedge clk or posedge cold_reset) begin
        if (cold_reset) cpu_reset_q <= '1;
        else if (reset_request || display_ack || !config_idle_sync_q) cpu_reset_q <= '1;
        else cpu_reset_q <= {cpu_reset_q[1:0], 1'b0};
    end
    wire rst = cpu_reset_q[2];
    wire iv, ir, iid, ov, orr, oid, dv, dr, dw, dov, dorr, de, fence, fence_ack;
    wire [31:0] ia, da, wd, rd;
    wire [63:0] idata;
    wire [1:0] ie, size;
    wire [3:0] mask;
    wire [2:0] owner, ro;
    wire retirement_t retired [2];
    logic [63:0] clocks_q;
    always_ff @(posedge clk) begin
        if (rst) clocks_q <= 0;
        else clocks_q <= clocks_q + 1'b1;
    end
    cpu #(.BootPc(32'h80000000), .TrapEntry(32'h80000100), .BtbEntries(64), .RasDepth(8),
        .LoadHandoff(1), .NormalRamBase(32'h80000000), .NormalRamLimit(32'h80007fe0)) u_cpu (
        .clk_i(clk), .rst_i(rst), .quiesce_i(quiesce), .quiescent_o(quiet),
        .i_req_valid_o(iv), .i_req_ready_i(ir), .i_req_addr_o(ia), .i_req_id_o(iid),
        .i_rsp_valid_i(ov), .i_rsp_ready_o(orr), .i_rsp_data_i(idata), .i_rsp_error_i(ie), .i_rsp_id_i(oid),
        .d_req_valid_o(dv), .d_req_ready_i(dr), .d_req_addr_o(da), .d_req_data_o(wd),
        .d_req_write_o(dw), .d_req_mask_o(mask), .d_req_size_o(size), .d_req_owner_o(owner),
        .d_rsp_valid_i(dov), .d_rsp_ready_o(dorr), .d_rsp_data_i(rd), .d_rsp_error_i(de), .d_rsp_owner_i(ro),
        .sync_o(fence), .sync_i(fence_ack), .time_i(clocks_q),
        .irq_software_i(1'b0), .irq_timer_i(1'b0), .irq_external_i(1'b0),
        .retire_o(retired), .trap_o(cpu_trap), .trap_pc_o(), .trap_cause_o(), .trap_tval_o());
    wire biv, bir, biid, bov, borr, boid, bdv, bdr, bdw, bdov, bdorr, bde, bfence, bfence_ack;
    wire [31:0] bia, bda, bwd, brd;
    wire [63:0] bidata;
    wire [1:0] bie;
    wire [3:0] bmask;
    wire [2:0] bowner, bro;
    cache_frontend #(.CACHE_ENABLE(CACHE_ENABLE),.IBypass(0),.DBypass(DBYPASS),.StoreBufferEntries(4),.IBytes(IBYTES),.PostedWriteHit(1),.ClassifyBypass(1)) u_cache (
        .clk_i(clk),.rst_i(rst),
        .i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
        .i_valid_o(ov),.i_ready_i(orr),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
        .d_valid_i(dv),.d_ready_o(dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),
        .d_mask_i(mask),.d_size_i(size),.d_owner_i(owner),
        .d_valid_o(dov),.d_ready_i(dorr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
        .sync_i(fence),.sync_o(fence_ack),
        .mi_valid_o(biv),.mi_ready_i(bir),.mi_addr_o(bia),.mi_id_o(biid),
        .mi_valid_i(bov),.mi_ready_o(borr),.mi_data_i(bidata),.mi_error_i(bie),.mi_id_i(boid),
        .md_valid_o(bdv),.md_ready_i(bdr),.md_addr_o(bda),.md_data_o(bwd),.md_write_o(bdw),
        .md_mask_o(bmask),.md_owner_o(bowner),
        .md_valid_i(bdov),.md_ready_o(bdorr),.md_data_i(brd),.md_error_i(bde),.md_owner_i(bro),
        .mem_sync_o(bfence),.mem_sync_i(bfence_ack),.drained_o(cache_drained));
    wire io_select = bda == 32'h80007fe0 || bda[31:13] == (32'h40000000 >> 13);
    wire ram_ready, ram_valid, ram_error, io_ready, io_valid, io_error;
    wire [31:0] ram_data, io_data;
    wire [2:0] ram_owner, io_owner;
    wire room = !(ram_valid || io_valid) || bdorr;
    assign bdr = !rst && room && (io_select ? io_ready : ram_ready);
    assign bdov = ram_valid || io_valid;
    assign brd = io_valid ? io_data : ram_data;
    assign bde = io_valid ? io_error : ram_error;
    assign bro = io_valid ? io_owner : ram_owner;
    pango_exec_ram #(.Bytes(32768), .Base(32'h80000000), .InitLow(InitLow), .InitHigh(InitHigh)) u_ram (
        .clk_i(clk), .rst_i(rst), .i_valid_i(biv && !rst), .i_ready_o(bir), .i_addr_i(bia), .i_id_i(biid),
        .i_valid_o(bov), .i_ready_i(borr), .i_data_o(bidata), .i_error_o(bie), .i_id_o(boid),
        .d_valid_i(bdv && !rst && !io_select && room), .d_ready_o(ram_ready),
        .d_addr_i(bda), .d_data_i(bwd), .d_write_i(bdw), .d_mask_i(bmask), .d_owner_i(bowner),
        .d_valid_o(ram_valid), .d_ready_i(bdorr), .d_data_o(ram_data), .d_error_o(ram_error), .d_owner_o(ram_owner),
        .sync_i(bfence), .sync_o(bfence_ack));
    wire [7:0] uart_data;
    wire [10:0] page_address;
    wire [7:0] page_data;
    wire [31:0] snapshot_cycles, snapshot_instructions;
    bench_io u_io (
        .clk_i(clk), .rst_i(cold_reset || clear), .running_i(running), .hdmi_mode_i(hdmi_mode),
        .release_uart_i((result_ready || run_error) && !hdmi_mode), .failed_i(run_error), .snapshot_busy_i(display_ack), .retire_i(retired),
        .valid_i(bdv && !rst && io_select && room), .write_i(bdw), .ready_o(io_ready),
        .address_i(bda), .data_i(bwd), .mask_i(bmask), .owner_i(bowner),
        .valid_o(io_valid), .ready_i(bdorr), .data_o(io_data), .error_o(io_error), .owner_o(io_owner),
        .committed_o(committed), .fault_o(io_fault), .crc_ok_o(crc_ok), .formal_o(formal_result),
        .measured_o(measuring), .cycles_o(snapshot_cycles), .instructions_o(snapshot_instructions),
        .uart_ready_i(uart_ready), .uart_valid_o(uart_valid), .uart_data_o(uart_data),
        .pixel_clk_i(pixel_clk), .page_address_i(page_address), .page_data_o(page_data));
    uart_tx #(.ClockHz(100000000), .Baud(Baud)) u_uart (
        .clk_i(clk), .rst_i(cold_reset || clear), .valid_i(uart_valid), .ready_o(uart_ready),
        .data_i(uart_data), .tx_o(uart_tx_o));
    wire display_request = (result_ready || run_error) && hdmi_mode;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic pixel_enable_meta_q, pixel_enable_q;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [2:0] pixel_reset_q;
    // CPU command crosses a two-flop enable synchronizer. Only PLL lock
    // asynchronously asserts reset; CPU state never drives pixel reset pins.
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
