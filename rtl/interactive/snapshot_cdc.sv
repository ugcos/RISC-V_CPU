// Bundled-data level handshake. Source holds data from req through ack and
// display; destination reset is asserted while measuring, never live sampling.
module snapshot_cdc #(
    parameter integer Width = 65
) (
    input logic src_clk_i, src_rst_i, request_i,
    input logic [Width-1:0] data_i,
    output logic acknowledged_o,
    input logic dst_clk_i, dst_rst_i,
    output logic valid_o,
    output logic [Width-1:0] data_o
);
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic request_meta_q, request_sync_q;
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic ack_meta_q;
    logic settle_q;
    always_ff @(posedge src_clk_i) begin
        if (src_rst_i) begin
            ack_meta_q <= 0;
            acknowledged_o <= 0;
        end else begin
            ack_meta_q <= valid_o;
            acknowledged_o <= ack_meta_q;
        end
    end
    always_ff @(posedge dst_clk_i or posedge dst_rst_i) begin
        if (dst_rst_i) begin
            request_meta_q <= 0;
            request_sync_q <= 0;
            settle_q <= 0;
            valid_o <= 0;
            data_o <= 0;
        end else begin
            request_meta_q <= request_i;
            request_sync_q <= request_meta_q;
            settle_q <= request_sync_q;
            if (!request_sync_q) valid_o <= 0;
            else if (settle_q && !valid_o) begin
                data_o <= data_i;
                valid_o <= 1;
            end
        end
    end
endmodule
