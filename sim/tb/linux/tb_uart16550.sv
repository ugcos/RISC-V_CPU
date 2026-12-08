// B2 unit test: uart16550_lite.sv as the Linux 8250 driver uses it. External loopback TX->RX
// (the TB can override the RX line to inject a framing error), divisor latch, FIFOs, LSR/IIR
// encodings, RBR pops exactly once per read, overrun, internal loopback, SLVERR rules.
`timescale 1ns/1ps
module tb_uart16550_core #(parameter integer TxDepth = 16, RxDepth = 16);
  logic clk = 0, rst = 1;
  always #5 clk = ~clk;
  logic [31:0] awaddr = 0, wdata = 0, araddr = 0;
  logic [3:0] wstrb = 0;
  logic awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  wire awready, wready, bvalid, arready, rvalid, tx, irq;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  logic force_rx = 0, rx_forced = 1;
  wire rx = force_rx ? rx_forced : tx;
  integer checks = 0;
  uart16550_lite #(.TxDepth(TxDepth), .RxDepth(RxDepth)) dut (.clk_i(clk), .rst_i(rst),
    .s_awaddr(awaddr), .s_awvalid(awvalid), .s_awready(awready), .s_wdata(wdata), .s_wstrb(wstrb),
    .s_wvalid(wvalid), .s_wready(wready), .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
    .s_araddr(araddr), .s_arvalid(arvalid), .s_arready(arready), .s_rdata(rdata), .s_rresp(rresp),
    .s_rvalid(rvalid), .s_rready(rready), .rx_i(rx), .tx_o(tx), .irq_o(irq));
  task automatic check(input bit ok, input string what);
    if (!ok) $fatal(1, "UART check failed: %s", what);
    checks++;
  endtask
  task automatic wr(input integer reg_i, input logic [31:0] d, input logic [3:0] s = 4'hf, output logic [1:0] resp);
    @(negedge clk); awaddr = 32'h40002000 + reg_i * 4; wdata = d; wstrb = s; awvalid = 1; wvalid = 1; bready = 1;
    do @(posedge clk); while (!(awready && wready));
    @(negedge clk); awvalid = 0; wvalid = 0;
    while (!bvalid) @(posedge clk);
    resp = bresp; @(negedge clk); bready = 0;
  endtask
  task automatic rd(input integer reg_i, output logic [7:0] d);
    @(negedge clk); araddr = 32'h40002000 + reg_i * 4; arvalid = 1; rready = 1;
    do @(posedge clk); while (!arready);
    @(negedge clk); arvalid = 0;
    while (!rvalid) @(posedge clk);
    d = rdata[7:0]; check(rresp == 0, "read OKAY"); @(negedge clk); rready = 0;
  endtask
  task automatic wait_lsr(input logic [7:0] m, input integer limit = 400000);
    logic [7:0] l; integer n = 0;
    do begin rd(5, l); n++; end while ((l & m) != m && n < limit);
    check((l & m) == m, "LSR condition reached");
  endtask
  logic [1:0] r;
  logic [7:0] d, l;
  localparam integer Div = 2;               // 100 MHz / (16*2): a 32-cycle bit
  initial begin
    repeat (3) @(negedge clk); rst = 0;
    rd(5, l); check(l == 8'h60, "reset LSR = THRE|TEMT");
    rd(2, d); check(d == 8'h01, "reset IIR: no interrupt, FIFOs off");
    // divisor latch
    wr(3, 8'h83, , r); wr(0, Div, , r); wr(1, 0, , r);
    rd(0, d); check(d == Div, "DLL reads back with DLAB=1");
    rd(1, d); check(d == 0, "DLM reads back with DLAB=1");
    wr(3, 8'h03, , r); rd(3, d); check(d == 8'h03, "LCR 8N1");
    wr(2, 8'h07, , r); rd(2, d); check(d == 8'hc1, "FIFOs enabled, no interrupt");
    wr(1, 8'h02, , r); rd(2, d); check(d == 8'hc2 && irq, "THRE interrupt id with ETBEI");
    wr(1, 8'h00, , r); rd(2, d); check(d == 8'hc1 && !irq, "no interrupt with IER=0");
    wr(7, 8'h5a, , r); rd(7, d); check(d == 8'h5a, "SCR");
    // external loopback: four bytes in order
    wr(0, 8'h55, , r); wr(0, 8'ha3, , r); wr(0, 8'h00, , r); wr(0, 8'hff, , r);
    rd(5, l); check(!l[5], "THRE clears while bytes are queued");
    wait_lsr(8'h40);                         // TEMT: all four frames sent
    rd(5, l); check(l[0], "DR after reception");
    wr(1, 8'h01, , r); rd(2, d); check(d == 8'hc4, "RX data interrupt id with ERBFI");
    rd(0, d); check(d == 8'h55, "byte 0");
    rd(0, d); check(d == 8'ha3, "byte 1 (previous read popped exactly once)");
    rd(0, d); check(d == 8'h00, "byte 2");
    rd(0, d); check(d == 8'hff, "byte 3");
    rd(5, l); check(!l[0], "DR clears when the FIFO is empty");
    rd(0, d); check(d == 8'h00, "RBR read of an empty FIFO returns 0 without popping");
    wr(1, 8'h00, , r);
    // overrun: RxDepth+2 bytes without reading -> RxDepth kept, OE set, LSR read clears OE
    // (sent in TX-FIFO-sized groups; TEMT between groups so no byte is dropped on the TX side)
    for (int i = 0; i < RxDepth; i++) begin wr(0, i, , r); if (i % TxDepth == TxDepth - 1) wait_lsr(8'h40); end
    wait_lsr(8'h40);
    for (int i = RxDepth; i < RxDepth + 2; i++) wr(0, i, , r);
    // wait for both frames without polling LSR (an LSR read clears OE)
    repeat (3 * 10 * 16 * Div) @(posedge clk);
    rd(5, l); check(l[1] && l[0], "OE after a full RX FIFO");
    rd(5, l); check(!l[1], "OE cleared by reading LSR");
    for (int i = 0; i < RxDepth; i++) begin rd(0, d); check(d == 8'(i), "FIFO order kept, overflow bytes dropped"); end
    // TX FIFO depth: TxDepth+8 back-to-back writes. The shifter drains a few bytes meanwhile (a frame is 320
    // cycles here), so check that the FIFO filled (tx_n_q reached TxDepth), that some writes were dropped, and
    // that the bytes that did arrive are an in-order prefix (needs RxDepth > TxDepth + 8).
    if (RxDepth > TxDepth + 8) begin
      int full_seen = 0, got = 0;
      fork
        for (int i = 0; i < TxDepth + 8; i++) wr(0, 8'(i + 3), , r);
        repeat ((TxDepth + 8) * 12) begin @(posedge clk); if (dut.tx_n_q == TxDepth) full_seen = 1; end
      join
      check(full_seen == 1, "TX FIFO count reaches TxDepth");
      wait_lsr(8'h40);
      do begin rd(5, l); if (l[0]) begin rd(0, d); check(d == 8'(got + 3), "TX bytes arrive in order"); got++; end end
      while (l[0]);
      check(got >= TxDepth && got < TxDepth + 8, "writes to a full TX FIFO are dropped");
    end
    // FCR clears RX
    wr(0, 8'h11, , r); wait_lsr(8'h41);
    wr(2, 8'h03, , r); rd(5, l); check(!l[0], "FCR clears the RX FIFO");
    // framing error: drive a frame with stop bit 0
    force_rx = 1; rx_forced = 1; repeat (200) @(posedge clk);
    rx_forced = 0; repeat (10 * 16 * Div) @(posedge clk);   // start + 8 zero data bits + zero stop
    rx_forced = 1; repeat (4 * 16 * Div) @(posedge clk);
    // IIR first: reading LSR clears FE
    wr(1, 8'h05, , r); rd(2, d); check(d[3:0] == 4'h6, "line status interrupt has top priority over RX data");
    rd(5, l); check(l[3], "FE on a zero stop bit");
    rd(5, l); check(!l[3], "FE cleared by reading LSR");
    wr(1, 8'h00, , r); rd(0, d); force_rx = 0;
    // internal loopback: TX line held idle, data looped inside
    wr(4, 8'h10, , r); repeat (5) @(posedge clk); check(tx == 1, "TX idle in loopback");
    force_rx = 1; rx_forced = 0;                               // external line busy: must be ignored
    wr(0, 8'h3c, , r);
    for (int i = 0; i < 12 * 16 * Div; i++) begin @(posedge clk); check(tx == 1, "TX stays idle"); end
    wait_lsr(8'h41);
    rd(0, d); check(d == 8'h3c, "loopback byte");
    force_rx = 0; rx_forced = 1; wr(4, 8'h00, , r);
    // word-only accesses
    wr(7, 8'h77, 4'h1, r); check(r == 2'b10, "byte write: SLVERR");
    rd(7, d); check(d == 8'h5a, "rejected write has no effect");
    $display("V2_PASS checks=%0d", checks);
    $finish;
  end
  initial begin #200000000; $fatal(1, "timeout"); end
endmodule
module tb_uart16550; tb_uart16550_core #(.TxDepth(16), .RxDepth(16)) t(); endmodule
module tb_uart16550_big; tb_uart16550_core #(.TxDepth(128), .RxDepth(256)) t(); endmodule
