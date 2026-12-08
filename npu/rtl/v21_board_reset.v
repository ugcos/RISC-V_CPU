`timescale 1ns/1ps
// Power-on reset for the DDR controller/PHY and the complete AXI fabric.
// KEY0 is START, never a reset.
//
// 2026-10-17 board fix: the HMIC_S v1.15 PHY resets its own PLLs during
// training (phy_pll_rst / tran_err_rst). The official test_ddr example never
// reacts to pll_lock, and it trains and passes BIST on this board. The earlier
// "re-reset everything on PLL lock loss" policy turned those internal PLL
// resets into an endless DDR re-initialization loop (LED2 and the core-domain
// heartbeat LED5 never came on). LOCK_LOSS_RESET now defaults to 0, matching
// the vendor example. Set it to 1 only after the PHY behaviour is proven.
module v21_board_reset #(
    parameter POR_CYCLES=270000,
    parameter LOCK_LOSS_RESET=0
) (
    input wire free_clk,pll_lock,output reg ddr_reset_n=0
);
    localparam POR_W=(POR_CYCLES<=1)?1:$clog2(POR_CYCLES);
    reg [POR_W-1:0] por_count=0;
    reg [1:0] lock_health_sync=0;
    reg lock_seen=0;
    always @(posedge free_clk or negedge pll_lock) begin
        if(!pll_lock) lock_health_sync<=0;
        else lock_health_sync<={lock_health_sync[0],1'b1};
    end
    always @(posedge free_clk) begin
        if(!ddr_reset_n) begin
            lock_seen<=0;
            if(POR_CYCLES<=1 || por_count>=POR_CYCLES-1) begin
                por_count<=0;ddr_reset_n<=1;
            end else por_count<=por_count+1'b1;
        end else if(LOCK_LOSS_RESET!=0) begin
            if(lock_health_sync[1]) lock_seen<=1;
            if(lock_seen && !lock_health_sync[1]) begin
                ddr_reset_n<=0;por_count<=0;lock_seen<=0;
            end
        end
    end
endmodule
