// T077 store-buffer copy: StoreBufferEntries/drained_o passthrough to cache_frontend.
// Test/system convenience composition. Physical board uses cache_frontend
// before its existing RAM/diagnostic decoder to preserve all peripheral IO.
module cache_exec_ram #(
    parameter bit CACHE_ENABLE = 1,
    parameter integer Bytes = 8192,
    parameter logic [31:0] Base = 32'h80000000,
    parameter InitLow = "NONE", InitHigh = "NONE",
    parameter integer StoreBufferEntries = 0,
    // T081-A2: this simulation-only model mirrors the board tops, which enable PostedWriteHit.
    parameter bit PostedWriteHit = 1
) (
    input wire clk_i, rst_i,
    input wire i_valid_i, output wire i_ready_o,
    input wire [31:0] i_addr_i, input wire i_id_i,
    output wire i_valid_o, input wire i_ready_i,
    output wire [63:0] i_data_o, output wire [1:0] i_error_o, output wire i_id_o,
    input wire d_valid_i, output wire d_ready_o,
    input wire [31:0] d_addr_i, d_data_i, input wire d_write_i,
    input wire [3:0] d_mask_i, input wire [1:0] d_size_i, input wire [2:0] d_owner_i,
    output wire d_valid_o, input wire d_ready_i,
    output wire [31:0] d_data_o, output wire d_error_o, output wire [2:0] d_owner_o,
    input wire sync_i, output wire sync_o,
    output wire drained_o
);
    wire iv, ir, iid, ov, orr, oid, dv, dr, dw, dov, dorr, de, sync, ack;
    wire [31:0] ia, da, wd, rd;
    wire [63:0] idata;
    wire [1:0] ie;
    wire [3:0] mask;
    wire [2:0] owner, ro;
    cache_frontend #(.CACHE_ENABLE(CACHE_ENABLE),.RamBase(Base),.RamLimit(Base+32'(Bytes)),.StoreBufferEntries(StoreBufferEntries),.PostedWriteHit(PostedWriteHit),.ClassifyBypass(1)) u_frontend (
        .clk_i(clk_i),.rst_i(rst_i),
        .i_valid_i(i_valid_i),.i_ready_o(i_ready_o),.i_addr_i(i_addr_i),.i_id_i(i_id_i),
        .i_valid_o(i_valid_o),.i_ready_i(i_ready_i),.i_data_o(i_data_o),.i_error_o(i_error_o),.i_id_o(i_id_o),
        .d_valid_i(d_valid_i),.d_ready_o(d_ready_o),.d_addr_i(d_addr_i),.d_data_i(d_data_i),.d_write_i(d_write_i),
        .d_mask_i(d_mask_i),.d_size_i(d_size_i),.d_owner_i(d_owner_i),
        .d_valid_o(d_valid_o),.d_ready_i(d_ready_i),.d_data_o(d_data_o),.d_error_o(d_error_o),.d_owner_o(d_owner_o),
        .sync_i(sync_i),.sync_o(sync_o),
        .mi_valid_o(iv),.mi_ready_i(ir),.mi_addr_o(ia),.mi_id_o(iid),
        .mi_valid_i(ov),.mi_ready_o(orr),.mi_data_i(idata),.mi_error_i(ie),.mi_id_i(oid),
        .md_valid_o(dv),.md_ready_i(dr),.md_addr_o(da),.md_data_o(wd),.md_write_o(dw),
        .md_mask_o(mask),.md_owner_o(owner),
        .md_valid_i(dov),.md_ready_o(dorr),.md_data_i(rd),.md_error_i(de),.md_owner_i(ro),
        .mem_sync_o(sync),.mem_sync_i(ack),.drained_o(drained_o));
    pango_exec_ram #(.Bytes(Bytes),.Base(Base),.InitLow(InitLow),.InitHigh(InitHigh)) u_backing (
        .clk_i(clk_i),.rst_i(rst_i),
        .i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
        .i_valid_o(ov),.i_ready_i(orr),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
        .d_valid_i(dv),.d_ready_o(dr),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),
        .d_mask_i(mask),.d_owner_i(owner),
        .d_valid_o(dov),.d_ready_i(dorr),.d_data_o(rd),.d_error_o(de),.d_owner_o(ro),
        .sync_i(sync),.sync_o(ack));
endmodule
