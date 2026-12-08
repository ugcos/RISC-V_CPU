// Output-only MS7210 wrapper. Official register sequence and I2C engine;
// controller prevents an extra trigger at the initialization/wait boundary.
module hdmi_tx_init (
    input wire config_clk,
    input wire reset_n,
    output wire initialized,
    output wire scl,
    inout wire sda
);
    wire [7:0] device_id, write_data, read_data;
    wire [15:0] address;
    wire trigger, write_read, busy, byte_over, sda_out, sda_enable;
    pg100_ms7210_ctl controller (
        .clk(config_clk), .rstn(reset_n), .init_over(initialized),
        .device_id(device_id), .iic_trig(trigger), .w_r(write_read),
        .addr(address), .data_in(write_data), .busy(busy),
        .data_out(read_data), .byte_over(byte_over)
    );
    iic_dri #(.CLK_FRE(10_000_000), .IIC_FREQ(400_000), .T_WR(1),
              .ADDR_BYTE(2), .LEN_WIDTH(3), .DATA_BYTE(1)) bus_driver (
        .clk(config_clk), .rstn(reset_n), .pluse(trigger),
        .device_id(device_id), .w_r(write_read), .byte_len(4'd1),
        .addr(address), .data_in(write_data), .busy(busy),
        .byte_over(byte_over), .data_out(read_data), .scl(scl),
        .sda_in(sda), .sda_out(sda_out), .sda_out_en(sda_enable)
    );
    // Never drive a high level against a slave. Board pull-up supplies '1'.
    assign sda = sda_enable && !sda_out ? 1'b0 : 1'bz;
endmodule
