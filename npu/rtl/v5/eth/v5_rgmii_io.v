`timescale 1ns/1ps
// RGMII physical layer for the MES2L676-100HP board (RTL8211F). Primitives, modes and delay values are
// taken unchanged from the board-verified example F:\PDS_Projects\2_11_ethernet_test\source\rgmii_interface.v
// and ethernet_test.v: RXC -> ref_clock (GTP_GPLL, STATIC_PHASE0=5) -> GTP_CLKBUFG = clk (RX and TX);
// RXD/RX_CTL: GTP_INBUF -> GTP_IODELAY_E2 (247 steps) -> GTP_IDDR_E1 SAME_PIPELINED;
// TXD/TX_CTL: GTP_ODDR_E1 SAME_EDGE (D0 low nibble, D1 high nibble) -> GTP_OUTBUF;
// TXC: GTP_ODDR_E1 (1,0) -> GTP_IODELAY_E2 (100 steps) -> GTP_OUTBUF. The PHY reset pin is driven from free_clk in the top.
module v5_rgmii_io (
    input wire rgmii_rxc, input wire rgmii_rx_ctl, input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, output wire rgmii_tx_ctl, output wire [3:0] rgmii_txd,
    output wire clk, output wire locked, input wire pll_rst,
    output reg rx_dv, output reg rx_er, output reg [7:0] rxd,
    input wire tx_en, input wire [7:0] txd
);
    wire rxc_pll;
    ref_clock u_pll(.clkout0(rxc_pll),.lock(locked),.clkin1(rgmii_rxc),.pll_rst(pll_rst));
    GTP_CLKBUFG u_bufg(.CLKIN(rxc_pll),.CLKOUT(clk));
    // ---------------- RX ----------------
    localparam [7:0] RX_STEP=8'd247, TX_STEP=8'd100;          // 0..247, ~10 ps/step (example values)
    wire [7:0] rx_step_g=(RX_STEP>>1)^RX_STEP, tx_step_g=(TX_STEP>>1)^TX_STEP;   // Gray code on the port
    wire ctl_ib, ctl_dly, ctl_q0, ctl_q1;
    GTP_INBUF #(.IOSTANDARD("LVCMOS33"),.TERM_DDR()) u_ctl_ib(.O(ctl_ib),.I(rgmii_rx_ctl));
    GTP_IODELAY_E2 #(.DELAY_STEP_VALUE(8'hE6),.DELAY_STEP_SEL("PORT"),.TDELAY_EN("FALSE")) u_ctl_dly(
        .DELAY_STEP(rx_step_g),.DO(ctl_dly),.DELAY_SEL(1'b1),.DI(ctl_ib),.EN_N(1'b0));
    GTP_IDDR_E1 #(.GRS_EN("TRUE"),.IDDR_MODE("SAME_PIPELINED"),.RS_TYPE("SYNC_RESET")) u_ctl_iddr(
        .Q0(ctl_q0),.Q1(ctl_q1),.CE(1'b1),.CLK(clk),.D(ctl_dly),.RS(1'b0));
    wire [7:0] d_q;
    genvar j;
    generate for(j=0;j<4;j=j+1) begin: rxg
        wire ib, dl;
        GTP_INBUF #(.IOSTANDARD("LVCMOS33"),.TERM_DDR()) u_ib(.O(ib),.I(rgmii_rxd[j]));
        GTP_IODELAY_E2 #(.DELAY_STEP_VALUE(8'hE6),.DELAY_STEP_SEL("PORT"),.TDELAY_EN("FALSE")) u_dly(
            .DELAY_STEP(rx_step_g),.DO(dl),.DELAY_SEL(1'b1),.DI(ib),.EN_N(1'b0));
        GTP_IDDR_E1 #(.GRS_EN("TRUE"),.IDDR_MODE("SAME_PIPELINED"),.RS_TYPE("ASYNC_RESET")) u_iddr(
            .Q0(d_q[j]),.Q1(d_q[j+4]),.CE(1'b1),.CLK(clk),.D(dl),.RS(1'b0));
    end endgenerate
    always @(posedge clk) begin rxd<=d_q; rx_dv<=ctl_q0; rx_er<=ctl_q0^ctl_q1; end
    // ---------------- TX ----------------
    wire [3:0] txd_ob; wire ctl_ob, txc_ob, txc_dly;
    generate for(j=0;j<4;j=j+1) begin: txg
        GTP_ODDR_E1 #(.GRS_EN("TRUE"),.ODDR_MODE("SAME_EDGE"),.RS_TYPE("ASYNC_RESET")) u_oddr(
            .Q(txd_ob[j]),.CE(1'b1),.CLK(clk),.D0(txd[j]),.D1(txd[j+4]),.RS(1'b0));
        GTP_OUTBUF #(.IOSTANDARD("LVCMOS33"),.SLEW_RATE("FAST"),.DRIVE_STRENGTH("4")) u_ob(.I(txd_ob[j]),.O(rgmii_txd[j]));
    end endgenerate
    GTP_ODDR_E1 #(.GRS_EN("TRUE"),.ODDR_MODE("SAME_EDGE"),.RS_TYPE("ASYNC_RESET")) u_ctl_oddr(
        .Q(ctl_ob),.CE(1'b1),.CLK(clk),.D0(tx_en),.D1(tx_en),.RS(1'b0));
    GTP_OUTBUF #(.IOSTANDARD("LVCMOS33"),.SLEW_RATE("FAST"),.DRIVE_STRENGTH("4")) u_ctl_ob(.I(ctl_ob),.O(rgmii_tx_ctl));
    GTP_ODDR_E1 #(.GRS_EN("TRUE"),.ODDR_MODE("SAME_EDGE"),.RS_TYPE("ASYNC_RESET")) u_txc_oddr(
        .Q(txc_ob),.CE(1'b1),.CLK(clk),.D0(1'b1),.D1(1'b0),.RS(1'b0));
    // Deviation from the example: PDS 2025.2 rejects a constant VCC on DELAY_SEL of an output delay (E DRC-0034,
    // not raised by the example's 2022.2-SP6.4). The select is a real flop instead: 0 while the GPLL is unlocked,
    // 1 from the first clock after lock (same data1 chain and 100 steps as the example). The switch happens while
    // TX_CTL is still low (TX logic is held in reset for 3 clocks after lock), so the PHY sees only an idle TXC step.
    (* syn_preserve=1 *) reg txc_dly_sel;
    always @(posedge clk or negedge locked) if(!locked) txc_dly_sel<=1'b0; else txc_dly_sel<=1'b1;
    GTP_IODELAY_E2 #(.DELAY_STEP_SEL("PORT")) u_txc_dly(
        .DI(txc_ob),.DELAY_SEL(txc_dly_sel),.DELAY_STEP(tx_step_g),.DO(txc_dly),.EN_N(1'b0));
    GTP_OUTBUF #(.IOSTANDARD("LVCMOS33"),.SLEW_RATE("FAST"),.DRIVE_STRENGTH("4")) u_txc_ob(.I(txc_dly),.O(rgmii_txc));
endmodule
