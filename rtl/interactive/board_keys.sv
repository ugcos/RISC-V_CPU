module board_keys #(
    parameter integer DebounceCycles = 1000000
) (
    input logic clk_i, rst_i,
    input logic [4:0] key_n_i,
    output logic [4:0] press_o
);
    localparam integer CW = DebounceCycles < 2 ? 1 : $clog2(DebounceCycles);
    (* syn_preserve = 1, syn_srlstyle = "registers" *) logic [4:0] meta_q, sync_q;
    logic [4:0] stable_q;
    logic [CW-1:0] count_q [5];
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            meta_q <= '1;
            sync_q <= '1;
            stable_q <= '1;
            press_o <= 0;
            for (integer k = 0; k < 5; k = k + 1) count_q[k] <= 0;
        end else begin
            meta_q <= key_n_i;
            sync_q <= meta_q;
            press_o <= 0;
            for (integer k = 0; k < 5; k = k + 1) begin
                if (sync_q[k] == stable_q[k]) count_q[k] <= 0;
                else if (count_q[k] == DebounceCycles - 1) begin
                    count_q[k] <= 0;
                    stable_q[k] <= sync_q[k];
                    press_o[k] <= !sync_q[k];
                end else count_q[k] <= count_q[k] + 1'b1;
            end
        end
    end
endmodule
