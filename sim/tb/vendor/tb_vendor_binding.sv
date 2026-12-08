`timescale 1ns/1ps
module tb_vendor_binding;
  logic clk = 0;
  always #5 clk = ~clk;
  logic [15:0] addr_a = 0, addr_b = 0;
  logic [35:0] qa, qb;
  // Official compile_simlib USIM includes this installed behavioral model.
  // This binding smoke test alone does not qualify RAM functionality.
  GTP_GRS GRS_INST (.GRS_N(1'b1));
  GTP_DRM36K_E1 #(.GRS_EN("FALSE"), .DATA_WIDTH_A(32), .DATA_WIDTH_B(32)) u_ram (
    .CLKA(clk), .CLKB(clk), .ADDRA(addr_a), .ADDRB(addr_b),
    .DIA(36'b0), .DIB(36'b0), .DOA(qa), .DOB(qb),
    .WEA(1'b0), .WEB(1'b0), .CEA(1'b1), .CEB(1'b1),
    .RSTA(1'b0), .RSTB(1'b0), .ORCEA(1'b1), .ORCEB(1'b1),
    .CSA(3'b000), .CSB(3'b000), .BWEA(8'hff), .BWEB(4'hf),
    .ADDRA_HOLD(1'b0), .ADDRB_HOLD(1'b0), .CINA(1'b0), .CINB(1'b0),
    .INJECT_SBITERR(1'b0), .INJECT_DBITERR(1'b0)
  );
  initial begin
    repeat (4) @(negedge clk);
    if ($isunknown(qa) || $isunknown(qb)) $fatal(1, "Vendor init data unknown");
    if (qa !== 36'b0 || qb !== 36'b0) $fatal(1, "Expected zero primitive INIT");
    $display("V2_PASS checks=2");
    $finish;
  end
  initial begin #1000; $fatal(1, "timeout"); end
endmodule
