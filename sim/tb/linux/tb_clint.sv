// B1 unit test: clint.sv register map, 64-bit time reads (hi/lo/hi), mtimecmp written low then
// high as RV32 Linux does, MTIP/MSIP, writable mtime, SLVERR for non-word accesses.
`timescale 1ns/1ps
module tb_clint;
  logic clk = 0, rst = 1;
  always #5 clk = ~clk;
  logic [31:0] awaddr = 0, wdata = 0, araddr = 0;
  logic [3:0] wstrb = 0;
  logic awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  wire awready, wready, bvalid, arready, rvalid, msip, mtip;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  wire [63:0] time_o;
  integer checks = 0;
  clint #(.TickDivider(1)) dut (.clk_i(clk), .rst_i(rst),
    .s_awaddr(awaddr), .s_awvalid(awvalid), .s_awready(awready), .s_wdata(wdata), .s_wstrb(wstrb),
    .s_wvalid(wvalid), .s_wready(wready), .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready),
    .s_araddr(araddr), .s_arvalid(arvalid), .s_arready(arready), .s_rdata(rdata), .s_rresp(rresp),
    .s_rvalid(rvalid), .s_rready(rready), .msip_o(msip), .mtip_o(mtip), .time_o(time_o));
  task automatic check(input bit ok, input string what);
    if (!ok) $fatal(1, "CLINT check failed: %s", what);
    checks++;
  endtask
  task automatic wr(input logic [31:0] a, input logic [31:0] d, input logic [3:0] s, output logic [1:0] resp);
    @(negedge clk); awaddr = a; wdata = d; wstrb = s; awvalid = 1; wvalid = 1; bready = 1;
    do @(posedge clk); while (!(awready && wready));
    @(negedge clk); awvalid = 0; wvalid = 0;
    while (!bvalid) @(posedge clk);
    resp = bresp; @(negedge clk); bready = 0;
  endtask
  task automatic rd(input logic [31:0] a, output logic [31:0] d, output logic [1:0] resp);
    @(negedge clk); araddr = a; arvalid = 1; rready = 1;
    do @(posedge clk); while (!arready);
    @(negedge clk); arvalid = 0;
    while (!rvalid) @(posedge clk);
    d = rdata; resp = rresp; @(negedge clk); rready = 0;
  endtask
  localparam logic [31:0] B = 32'h40010000;
  logic [31:0] d, hi1, lo, hi2;
  logic [1:0] r;
  logic [63:0] t0, t1;
  initial begin
    repeat (3) @(negedge clk); rst = 0;
    check(!mtip && !msip, "no interrupt after reset (mtimecmp = all ones)");
    rd(B + 32'h4000, d, r); check(d == 32'hffffffff && r == 0, "mtimecmp low resets to ones");
    rd(B + 32'h4004, d, r); check(d == 32'hffffffff && r == 0, "mtimecmp high resets to ones");
    // 64-bit time read, Linux style: hi, lo, hi again
    rd(B + 32'hbffc, hi1, r); rd(B + 32'hbff8, lo, r); rd(B + 32'hbffc, hi2, r);
    check(hi1 == hi2 && r == 0, "stable high word");
    t0 = {hi1, lo};
    repeat (20) @(posedge clk);
    rd(B + 32'hbff8, lo, r); t1 = {hi2, lo};
    check(t1 > t0 && time_o >= t1, "mtime counts and time_o follows");
    // carry into the high word
    wr(B + 32'hbffc, 32'h0, 4'hf, r); wr(B + 32'hbff8, 32'hfffffff0, 4'hf, r); check(r == 0, "mtime write");
    repeat (40) @(posedge clk);
    rd(B + 32'hbffc, d, r); check(d == 32'h1, "mtime low->high carry");
    // timer: program a compare 50 ticks ahead, low word first then high word
    t0 = time_o + 64'd50;
    wr(B + 32'h4000, t0[31:0], 4'hf, r); wr(B + 32'h4004, t0[63:32], 4'hf, r);
    check(!mtip, "not pending before the compare value");
    while (time_o < t0) begin check(!mtip, "MTIP only at mtime >= mtimecmp"); @(posedge clk); end
    @(posedge clk); check(mtip, "MTIP at mtime >= mtimecmp");
    t1 = time_o + 64'h100000000;
    wr(B + 32'h4004, t1[63:32], 4'hf, r); @(posedge clk); check(!mtip, "MTIP clears when mtimecmp moves ahead");
    // software interrupt
    wr(B + 32'h0000, 32'h1, 4'hf, r); @(posedge clk); check(msip && r == 0, "MSIP set");
    rd(B + 32'h0000, d, r); check(d == 1, "MSIP reads back");
    wr(B + 32'h0000, 32'h0, 4'hf, r); @(posedge clk); check(!msip, "MSIP cleared");
    // non-word accesses
    wr(B + 32'h0000, 32'h1, 4'h1, r); @(posedge clk); check(r == 2'b10 && !msip, "byte write: SLVERR, no effect");
    rd(B + 32'h4001, d, r); check(r == 2'b10, "misaligned read: SLVERR");
    rd(B + 32'h1234, d, r); check(r == 0 && d == 0, "unmapped offset reads 0");
    $display("V2_PASS checks=%0d", checks);
    $finish;
  end
  initial begin #200000; $fatal(1, "timeout"); end
endmodule
