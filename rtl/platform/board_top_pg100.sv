// T077 serial candidate board top. Base: board-proven CPU2 board_top_pg100
// (Desktop/npu/RISCV_cpu2/rtl/platform/board_top_pg100.sv, read-only source).
// Changes: cache_frontend (16 KB ICache, 2 KB DCache, 4-entry store buffer)
// between the CPU and the shared RAM; console/mailbox decode moved to the
// memory side of the cache; quiescence also waits for the store buffer.
// The console word 0x80007fe0 and mailbox 0x80007ff0 lie outside the cacheable
// and store-buffer range [0x80000000, 0x80007fe0), so they stay ordered and uncached.
module board_top_pg100 #(
    parameter InitLow = "ram-low.hex", InitHigh = "ram-high.hex",
    parameter integer Baud = 115200, BtbEntries = 64, RasDepth = 8,
    parameter integer IBytes = 16384, StoreBufferEntries = 4,
    parameter bit DBypass = 0, // simulation-only diagnostic: D side straight to RAM
    parameter bit CacheEnable = 1 // simulation-only diagnostic: 0 = both sides straight to RAM
)(
    input wire clk27_i, key_n_i,
    output wire uart_tx_o, led_o
);
    import cpu_types_pkg::*;
    wire clk, locked, rst, cold_rst, quiesce, quiet, cache_drained;
    wire iv, ir, iid, ov, orr, oid, dv, dr, dw, dov, dorr, de, sync, ack;
    wire [31:0] ia, da, wd, rd;
    wire [63:0] idata;
    wire [1:0] ie, size;
    wire [3:0] mask;
    wire [2:0] owner, ro;
    wire biv, bir, biid, bov, borr, boid, bdv, bdr, bdw, bdov, bdorr, bde, bsync, back;
    wire [31:0] bia, bda, bwd, brd;
    wire [63:0] bidata;
    wire [1:0] bie;
    wire [3:0] bmask;
    wire [2:0] bowner, bro;
    wire ram_d_ready, console_select, uart_ready, uart_valid;
    wire retirement_t retired[2];
    logic [63:0] clocks_q;
    logic success_q;
    pango_clock100 u_clock(.clk_i(clk27_i),.rst_i(1'b0),.clk_o(clk),.locked_o(locked));
    board_reset_ctrl u_control(.clk_i(clk),.locked_i(locked),.key_n_i(key_n_i),
        .quiescent_i(quiet && cache_drained),.uart_idle_i(uart_ready),.rst_o(rst),.quiesce_o(quiesce),.cold_rst_o(cold_rst));
    cpu #(.BootPc(32'h80000000),.TrapEntry(32'h80000100),.BtbEntries(BtbEntries),.RasDepth(RasDepth),.LoadHandoff(1),
        .NormalRamBase(32'h80000000),.NormalRamLimit(32'h80007fe0)) u_cpu(
        .clk_i(clk),.rst_i(rst),.quiesce_i(quiesce),.quiescent_o(quiet),
        .i_req_valid_o(iv),.i_req_ready_i(ir),.i_req_addr_o(ia),.i_req_id_o(iid),
        .i_rsp_valid_i(ov),.i_rsp_ready_o(orr),.i_rsp_data_i(idata),.i_rsp_error_i(ie),.i_rsp_id_i(oid),
        .d_req_valid_o(dv),.d_req_ready_i(dr),.d_req_addr_o(da),.d_req_data_o(wd),
        .d_req_write_o(dw),.d_req_mask_o(mask),.d_req_size_o(size),.d_req_owner_o(owner),
        .d_rsp_valid_i(dov),.d_rsp_ready_o(dorr),.d_rsp_data_i(rd),.d_rsp_error_i(de),.d_rsp_owner_i(ro),
        .sync_o(sync),.sync_i(ack),.time_i(clocks_q),
        .irq_software_i(1'b0),.irq_timer_i(1'b0),.irq_external_i(1'b0),
        .retire_o(retired),.trap_o(),.trap_pc_o(),.trap_cause_o(),.trap_tval_o());
    cache_frontend #(.CACHE_ENABLE(CacheEnable),.IBypass(0),.DBypass(DBypass),.IBytes(IBytes),
        .StoreBufferEntries(StoreBufferEntries),.PostedWriteHit(1),.ClassifyBypass(1)) u_cache (
        .clk_i(clk),.rst_i(rst),
        .i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
        .i_valid_o(ov),.i_ready_i(orr),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
        .d_valid_i(dv),.d_ready_o(dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),
        .d_mask_i(mask),.d_size_i(size),.d_owner_i(owner),
        .d_valid_o(dov),.d_ready_i(dorr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
        .sync_i(sync),.sync_o(ack),
        .mi_valid_o(biv),.mi_ready_i(bir),.mi_addr_o(bia),.mi_id_o(biid),
        .mi_valid_i(bov),.mi_ready_o(borr),.mi_data_i(bidata),.mi_error_i(bie),.mi_id_i(boid),
        .md_valid_o(bdv),.md_ready_i(bdr),.md_addr_o(bda),.md_data_o(bwd),.md_write_o(bdw),
        .md_mask_o(bmask),.md_owner_o(bowner),
        .md_valid_i(bdov),.md_ready_o(bdorr),.md_data_i(brd),.md_error_i(bde),.md_owner_i(bro),
        .mem_sync_o(bsync),.mem_sync_i(back),.drained_o(cache_drained));
    // Mailboxes remain in real shared RAM. A console write is accepted only when
    // BOTH the RAM and the serializer can accept it (unchanged CPU2 rule, now on
    // the memory side of the cache).
    assign console_select = bdw && bda == 32'h80007fe0 && bmask[0];
    assign bdr = ram_d_ready && (!console_select || uart_ready);
    assign uart_valid = bdv && console_select && ram_d_ready;
    uart_tx #(.ClockHz(100000000),.Baud(Baud)) u_uart(.clk_i(clk),.rst_i(cold_rst),
        .valid_i(uart_valid),.ready_o(uart_ready),.data_i(bwd[7:0]),.tx_o(uart_tx_o));
    pango_exec_ram #(.Bytes(32768),.Base(32'h80000000),.InitLow(InitLow),.InitHigh(InitHigh)) u_ram(
        .clk_i(clk),.rst_i(rst),.i_valid_i(biv),.i_ready_o(bir),.i_addr_i(bia),.i_id_i(biid),
        .i_valid_o(bov),.i_ready_i(borr),.i_data_o(bidata),.i_error_o(bie),.i_id_o(boid),
        .d_valid_i(bdv && (!console_select || uart_ready)),.d_ready_o(ram_d_ready),
        .d_addr_i(bda),.d_data_i(bwd),.d_write_i(bdw),.d_mask_i(bmask),.d_owner_i(bowner),
        .d_valid_o(bdov),.d_ready_i(bdorr),.d_data_o(brd),.d_error_o(bde),.d_owner_o(bro),
        .sync_i(bsync),.sync_o(back));
    always_ff @(posedge clk) begin
        if (rst) begin clocks_q <= 0; success_q <= 0; end
        else begin
            clocks_q <= clocks_q + 1'b1;
            if (bdv && bdr && bdw && bda == 32'h80007ff0 && bmask == 4'hf) success_q <= bwd == 1;
        end
    end
    assign led_o = success_q;
endmodule
