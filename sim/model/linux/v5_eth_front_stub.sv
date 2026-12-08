// Simulation-only stand-in for npu/rtl/v5/eth/v5_eth_front.v (same ports) used by tb_soc_linux with SOC_NPU, where
// soc_linux_npu_top is built with ENABLE_ETH=0 and the testbench drives the datagram side directly. The real front end
// (RGMII primitives, RX PLL) is verified by the wt/eth-phyrst tests and boards; this stub keeps the vendor IO models out.
module v5_eth_front #(parameter [47:0] LOCAL_MAC=48'h02_00_00_56_35_01, parameter [31:0] LOCAL_IP=32'hC0A8010B,
                      parameter [15:0] LOCAL_PORT=16'd5005) (
    input wire rgmii_rxc, input wire rgmii_rx_ctl, input wire [3:0] rgmii_rxd,
    output wire rgmii_txc, output wire rgmii_tx_ctl, output wire [3:0] rgmii_txd, output wire phy_rstn,
    input wire clk, input wire rst_n,
    input wire pll_rst,
    output wire rx_valid, output wire [7:0] rx_data, output wire rx_last, input wire rx_re,
    input wire tx_we, input wire [7:0] tx_wd, input wire tx_end, output wire tx_full,
    output wire [31:0] status,
    output wire [511:0] rx_diag,
    input wire diag_snap_re,
    output reg [31:0] diag_snap_seq,
    output reg [127:0] diag_snap,
    input wire capture_arm_re, input wire [8:0] capture_raddr,
    output wire eth_core_rst_n,
    output wire [31:0] capture_status, output reg [31:0] capture_generation,
    output reg [191:0] capture_record, output wire [31:0] capture_rdata
);
    assign rgmii_txc = 0, rgmii_tx_ctl = 0, rgmii_txd = 0, phy_rstn = 1;
    assign rx_valid = 0, rx_data = 0, rx_last = 0, tx_full = 0, status = 0, rx_diag = 0;
    assign eth_core_rst_n = 1, capture_status = 0, capture_rdata = 0;
    initial begin diag_snap_seq = 0; diag_snap = 0; capture_generation = 0; capture_record = 0; end
endmodule
