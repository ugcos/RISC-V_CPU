`timescale 1ns/1ps
// Installed GTP functional model: one physical 1Kx32 TDP bank, no collisions.
// Checks are literal/algorithmic expectations independent of Vendor internals.
module tb_vendor_ram;
  logic clk = 0;
  always #5 clk = ~clk;
  GTP_GRS GRS_INST (.GRS_N(1'b1));
  logic [9:0] row_a = 0, row_b = 0;
  logic cea = 0, ceb = 0, web = 0, rst = 0, oce = 1;
  logic [3:0] be = 0;
  logic [31:0] wd = 0;
  wire [35:0] qa, qb, qa_reg;
  integer checks = 0;
  function automatic [35:0] pack32(input [31:0] d);
    return {1'b0,d[31:24],1'b0,d[23:16],1'b0,d[15:8],1'b0,d[7:0]};
  endfunction
  function automatic [31:0] unpack32(input [35:0] d);
    return {d[34:27],d[25:18],d[16:9],d[7:0]};
  endfunction
  for (genvar g=0; g<2; g++) begin : gen_ram
    wire [35:0] q;
    wire [35:0] q_b;
    GTP_DRM36K_E1 #(.GRS_EN("FALSE"), .DATA_WIDTH_A(32),
      .DATA_WIDTH_B(32), .RAM_DATA_WIDTH(32), .RAM_ADDR_WIDTH(10),
      .DOA_REG(g), .DOB_REG(0)) u_ram (
      .CLKA(clk), .CLKB(clk), .ADDRA({1'b1,row_a,5'b0}),
      .ADDRB({1'b1,row_b,5'b0}), .ADDRA_HOLD(1'b0), .ADDRB_HOLD(1'b0),
      .DIA(36'b0), .DIB(pack32(wd)), .DOA(q), .DOB(q_b),
      .WEA(1'b0), .WEB(web), .CEA(cea), .CEB(ceb),
      .RSTA(rst), .RSTB(rst), .ORCEA(oce), .ORCEB(1'b1),
      .CSA(3'b0), .CSB(3'b0), .BWEA(8'b0), .BWEB(be),
      .CINA(1'b0), .CINB(1'b0), .INJECT_SBITERR(1'b0), .INJECT_DBITERR(1'b0),
      .ECC_SBITERR(), .ECC_DBITERR(), .ECC_RDADDR(), .ECC_PARITY(), .COUTA(), .COUTB()
    );
    if (g==0) begin
      assign qa=q;
      assign qb=q_b;
    end
    else assign qa_reg=q;
  end
  task automatic check(input [31:0] got, input [31:0] expected, input string why);
    if (got !== expected) $fatal(1,"%s got=%h expected=%h",why,got,expected);
    checks++;
  endtask
  task automatic step;
    @(posedge clk); #1;
  endtask
  task automatic write_b(input [9:0] row, input [31:0] data, input [3:0] mask);
    @(negedge clk); cea=0; ceb=1; web=1; row_b=row; wd=data; be=mask;
    step();
    @(negedge clk); ceb=0; web=0;
  endtask
  task automatic read_a(input [9:0] row, input [31:0] expected);
    @(negedge clk); cea=1; row_a=row;
    step(); check(unpack32(qa),expected,"A synchronous read");
    step(); check(unpack32(qa_reg),expected,"A optional output register");
  endtask
  initial begin
    repeat(2) step();
    read_a(0,0);
    write_b(7,32'h12345678,4'hf);
    read_a(7,32'h12345678);
    write_b(7,32'haabbccdd,4'b0101);
    read_a(7,32'h12bb56dd);
    write_b(7,32'hdeadbeef,4'b0000);
    read_a(7,32'h12bb56dd);
    write_b(7,32'haabbccdd,4'b1010);
    read_a(7,32'haabbccdd);
    // Distinct addresses detect address/byte pin mapping mistakes.
    for (int n=0;n<16;n++) write_b(10'(n+32),32'h10203040+32'(n),4'hf);
    for (int n=0;n<16;n++) begin
      @(negedge clk); cea=1; row_a=10'(n+32);
      step(); check(unpack32(qa),32'h10203040+32'(n),"II=1 sequential read");
    end
    @(negedge clk); cea=0; row_a=99;
    repeat(3) begin step(); check(unpack32(qa),32'h1020304f,"CE holds output"); end
    @(negedge clk); rst=1;
    step(); check(unpack32(qa),0,"output reset");
    @(negedge clk); rst=0;
    read_a(7,32'haabbccdd); // reset did not clear array
    // No undefined cross-port read/write collision is used as expected data.
    if ($test$plusargs("negative")) check(32'h1,32'h2,"intentional checker negative");
    $display("V2_PASS checks=%0d",checks); $finish;
  end
  initial begin #20000; $fatal(1,"timeout"); end
endmodule
