// Linux SoC console UART: the subset of an NS16550A that the Linux 8250 driver uses (DT:
// compatible "ns16550a", reg-shift = 2, reg-io-width = 4, clock-frequency = ClockHz, no IRQ
// needed: with irq 0 the driver polls through IIR/LSR). AXI4-Lite slave in the style of
// soc_ctrl, word accesses only; register index = addr[4:2], data in bits [7:0].
//   0 RBR (read, pops RX FIFO) / THR (write) / DLL (DLAB=1)
//   1 IER (ERBFI, ETBEI, ELSI) / DLM (DLAB=1)
//   2 IIR (read) / FCR (write: enable, clear RX, clear TX)
//   3 LCR (stored; 8N1 is always used on the line, DLAB = bit 7)
//   4 MCR (stored; bit 4 = internal loopback TX -> RX)
//   5 LSR (DR, OE, FE, THRE, TEMT)
//   6 MSR (DCD, DSR, CTS asserted, no deltas)
//   7 SCR
// TxDepth/RxDepth-entry FIFOs (powers of two, default 16), 16x oversampling, baud = ClockHz / (16 * divisor).
// Deeper FIFOs (soc_linux_npu_top: RX 256, TX 128) let the polled 8250 driver (HZ=100, one poll per 10 ms)
// keep up with 115200 baud: RX gets ~115 bytes per poll, and with DT compatible "altr,16550-FIFO128" the
// driver writes 128 TX bytes per poll instead of 16. The register interface is unchanged.
// IIR priority: line status (OE/FE, ELSI) > RX data (DR, ERBFI) > THR empty (TX FIFO empty,
// ETBEI; level-sensitive) > none (0x01). FIFO-enabled bits 7:6 follow FCR[0]. irq_o mirrors
// "an interrupt is pending" for an optional interrupt line.
module uart16550_lite #(parameter integer ClockHz = 100000000, parameter integer TxDepth = 16,
                        parameter integer RxDepth = 16) (
    input wire clk_i, rst_i,
    input wire [31:0] s_awaddr, input wire s_awvalid, output wire s_awready,
    input wire [31:0] s_wdata, input wire [3:0] s_wstrb, input wire s_wvalid, output wire s_wready,
    output wire [1:0] s_bresp, output wire s_bvalid, input wire s_bready,
    input wire [31:0] s_araddr, input wire s_arvalid, output wire s_arready,
    output wire [31:0] s_rdata, output wire [1:0] s_rresp, output wire s_rvalid, input wire s_rready,
    input wire rx_i,
    output wire tx_o,
    output wire irq_o
);
    // ---------------- registers and AXI-Lite (soc_ctrl handshake) ----------------
    logic aw_have_q, w_have_q, rvalid_q, bvalid_q;
    logic [31:0] awaddr_q, wdata_q, rdata_q;
    logic [3:0] wstrb_q;
    logic [1:0] rresp_q, bresp_q;
    logic [7:0] dll_q, dlm_q, ier_q, lcr_q, mcr_q, scr_q;
    logic fifo_en_q, oe_q, fe_q;
    wire dlab = lcr_q[7];
    // ---------------- FIFOs ----------------
    localparam integer TB = $clog2(TxDepth), RB = $clog2(RxDepth);
    logic [7:0] txf [0:TxDepth-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [7:0] rxf [0:RxDepth-1] /* synthesis syn_ramstyle = "lut_ram" */;
    logic [TB-1:0] tx_wp_q, tx_rp_q;
    logic [RB-1:0] rx_wp_q, rx_rp_q;
    logic [TB:0] tx_n_q;
    logic [RB:0] rx_n_q;
    // TX shifter
    logic tx_busy_q, tx_line_q;
    logic [9:0] tx_shift_q;
    logic [3:0] tx_bits_q;
    // baud tick (16x)
    logic [15:0] div_cnt_q;
    wire [15:0] divisor = {dlm_q, dll_q} == 0 ? 16'd1 : {dlm_q, dll_q};
    wire tick16 = div_cnt_q == divisor - 1;
    logic [3:0] tx_sub_q;
    // RX
    logic [2:0] rx_sync_q;
    logic rx_busy_q;
    logic [3:0] rx_sub_q, rx_bits_q;
    logic [7:0] rx_shift_q;
    wire line_in = mcr_q[4] ? tx_line_q : rx_sync_q[2];
    assign tx_o = mcr_q[4] ? 1'b1 : tx_line_q;
    wire dr = rx_n_q != 0;
    wire thre = tx_n_q == 0;
    wire temt = thre && !tx_busy_q;
    wire [7:0] lsr = {1'b0, temt, thre, 1'b0, fe_q, 1'b0, oe_q, dr};
    wire ls_int = ier_q[2] && (oe_q || fe_q);
    wire rd_int = ier_q[0] && dr;
    wire th_int = ier_q[1] && thre;
    wire [3:0] iir_id = ls_int ? 4'h6 : rd_int ? 4'h4 : th_int ? 4'h2 : 4'h1;
    wire [7:0] iir = {{2{fifo_en_q}}, 2'b00, iir_id};
    assign irq_o = !iir_id[0];
    assign s_arready = !rst_i && !rvalid_q && !bvalid_q && !aw_have_q && !w_have_q;
    assign s_awready = !rst_i && !rvalid_q && !bvalid_q && !aw_have_q && !s_arvalid;
    assign s_wready = !rst_i && !rvalid_q && !bvalid_q && !w_have_q && !s_arvalid;
    assign s_rvalid = rvalid_q && !rst_i;
    assign s_rdata = rdata_q;
    assign s_rresp = rresp_q;
    assign s_bvalid = bvalid_q && !rst_i;
    assign s_bresp = bresp_q;
    wire aw_now = aw_have_q || (s_awvalid && s_awready);
    wire w_now = w_have_q || (s_wvalid && s_wready);
    wire [31:0] wa = aw_have_q ? awaddr_q : s_awaddr;
    wire [31:0] wd = w_have_q ? wdata_q : s_wdata;
    wire [3:0] ws = w_have_q ? wstrb_q : s_wstrb;
    wire do_write = aw_now && w_now && !bvalid_q && !rvalid_q;
    wire write_ok = ws == 4'hf && wa[1:0] == 0;
    wire read_fire = s_arvalid && s_arready;
    wire read_ok = s_araddr[1:0] == 0;
    wire [2:0] rreg = s_araddr[4:2];
    wire [2:0] wreg = wa[4:2];
    wire rbr_pop = read_fire && read_ok && rreg == 0 && !dlab && dr;          // exactly once per accepted read
    wire lsr_read = read_fire && read_ok && rreg == 5;                         // clears OE/FE
    wire thr_push = do_write && write_ok && wreg == 0 && !dlab && tx_n_q != TxDepth; // full FIFO drops the byte
    wire fcr_write = do_write && write_ok && wreg == 2;
    wire rx_done;                                                               // a complete frame this cycle
    wire tx_start = !tx_busy_q && tx_n_q != 0 && tick16 && tx_sub_q == 15;
    always_ff @(posedge clk_i) begin
        if (rst_i) begin
            aw_have_q <= 0; w_have_q <= 0; rvalid_q <= 0; bvalid_q <= 0;
            awaddr_q <= 0; wdata_q <= 0; wstrb_q <= 0; rdata_q <= 0; rresp_q <= 0; bresp_q <= 0;
            dll_q <= 0; dlm_q <= 0; ier_q <= 0; lcr_q <= 8'h03; mcr_q <= 0; scr_q <= 0;
            fifo_en_q <= 0; oe_q <= 0; fe_q <= 0;
            tx_wp_q <= 0; tx_rp_q <= 0; tx_n_q <= 0; rx_wp_q <= 0; rx_rp_q <= 0; rx_n_q <= 0;
            tx_busy_q <= 0; tx_line_q <= 1; tx_shift_q <= '1; tx_bits_q <= 0; tx_sub_q <= 0;
            div_cnt_q <= 0; rx_sync_q <= 3'b111; rx_busy_q <= 0; rx_sub_q <= 0; rx_bits_q <= 0; rx_shift_q <= 0;
        end else begin
            // ---- AXI-Lite
            if (s_rvalid && s_rready) rvalid_q <= 0;
            if (s_bvalid && s_bready) bvalid_q <= 0;
            if (read_fire) begin
                rvalid_q <= 1; rresp_q <= read_ok ? 2'b00 : 2'b10; rdata_q <= 0;
                if (read_ok) case (rreg)
                    3'd0: rdata_q <= dlab ? {24'b0, dll_q} : {24'b0, dr ? rxf[rx_rp_q] : 8'h00};
                    3'd1: rdata_q <= dlab ? {24'b0, dlm_q} : {24'b0, 4'b0, ier_q[3:0]};
                    3'd2: rdata_q <= {24'b0, iir};
                    3'd3: rdata_q <= {24'b0, lcr_q};
                    3'd4: rdata_q <= {24'b0, mcr_q};
                    3'd5: rdata_q <= {24'b0, lsr};
                    3'd6: rdata_q <= 32'h000000b0;
                    3'd7: rdata_q <= {24'b0, scr_q};
                endcase
            end
            if (s_awvalid && s_awready) begin aw_have_q <= 1; awaddr_q <= s_awaddr; end
            if (s_wvalid && s_wready) begin w_have_q <= 1; wdata_q <= s_wdata; wstrb_q <= s_wstrb; end
            if (do_write) begin
                aw_have_q <= 0; w_have_q <= 0; bvalid_q <= 1;
                bresp_q <= write_ok ? 2'b00 : 2'b10;
                if (write_ok) case (wreg)
                    3'd0: if (dlab) dll_q <= wd[7:0];
                    3'd1: if (dlab) dlm_q <= wd[7:0]; else ier_q <= {4'b0, wd[3:0]};
                    3'd2: fifo_en_q <= wd[0];
                    3'd3: lcr_q <= wd[7:0];
                    3'd4: mcr_q <= {3'b0, wd[4:0]};
                    3'd7: scr_q <= wd[7:0];
                    default: begin end
                endcase
            end
            if (lsr_read) begin oe_q <= 0; fe_q <= 0; end
            // ---- baud generator
            div_cnt_q <= tick16 ? 0 : div_cnt_q + 1;
            if (tick16) tx_sub_q <= tx_sub_q + 1;
            // ---- TX FIFO and shifter (10-bit frame: start, 8 data LSB first, stop)
            if (thr_push) begin txf[tx_wp_q] <= wd[7:0]; tx_wp_q <= tx_wp_q + 1; end
            if (tx_start) begin
                tx_busy_q <= 1; tx_shift_q <= {1'b1, txf[tx_rp_q], 1'b0}; tx_bits_q <= 0; tx_rp_q <= tx_rp_q + 1;
            end else if (tx_busy_q && tick16 && tx_sub_q == 15) begin
                if (tx_bits_q == 9) tx_busy_q <= 0;
                else begin tx_shift_q <= {1'b1, tx_shift_q[9:1]}; tx_bits_q <= tx_bits_q + 1; end
            end
            tx_line_q <= tx_busy_q ? tx_shift_q[0] : 1'b1;
            tx_n_q <= tx_n_q + (TB+1)'(thr_push) - (TB+1)'(tx_start);
            if (fcr_write && wd[2]) begin tx_wp_q <= 0; tx_rp_q <= 0; tx_n_q <= 0; end
            // ---- RX: synchronizer, start detect, sample mid-bit, stop check
            rx_sync_q <= {rx_sync_q[1:0], rx_i};
            if (tick16) begin
                if (!rx_busy_q) begin
                    if (!line_in) begin rx_busy_q <= 1; rx_sub_q <= 0; rx_bits_q <= 0; end
                end else begin
                    rx_sub_q <= rx_sub_q + 1;
                    if (rx_sub_q == 7) begin
                        if (rx_bits_q == 0 && line_in) rx_busy_q <= 0;           // glitch, not a start bit
                        else if (rx_bits_q >= 1 && rx_bits_q <= 8) rx_shift_q <= {line_in, rx_shift_q[7:1]};
                        if (rx_bits_q == 9) rx_busy_q <= 0;
                        rx_bits_q <= rx_bits_q + 1;
                    end
                end
            end
            if (rx_done) begin
                if (!line_in) fe_q <= 1;
                if (rx_n_q == RxDepth && !rbr_pop) oe_q <= 1;
                else begin rxf[rx_wp_q] <= rx_shift_q; rx_wp_q <= rx_wp_q + 1; end
            end
            if (rbr_pop) rx_rp_q <= rx_rp_q + 1;
            rx_n_q <= rx_n_q + (RB+1)'(rx_done && !(rx_n_q == RxDepth && !rbr_pop)) - (RB+1)'(rbr_pop);
            if (fcr_write && wd[1]) begin rx_wp_q <= 0; rx_rp_q <= 0; rx_n_q <= 0; end
        end
    end
    assign rx_done = tick16 && rx_busy_q && rx_sub_q == 7 && rx_bits_q == 9;
`ifndef SYNTHESIS
    always @(posedge clk_i) if (!rst_i) begin
        if (tx_n_q > TxDepth || rx_n_q > RxDepth) $fatal(1, "UART FIFO count overflow");
        if (rbr_pop && rx_n_q == 0) $fatal(1, "UART RBR pop from empty FIFO");
    end
`endif
endmodule
