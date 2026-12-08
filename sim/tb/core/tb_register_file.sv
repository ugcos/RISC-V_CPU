`timescale 1ns/1ps
module tb_register_file;
  logic clk=0;
  always #5 clk=~clk;
  logic [4:0] rs_addr[4];
  wire [31:0] rs_data[4];
  logic [1:0] we=0;
  logic [4:0] rd_addr[2];
  logic [31:0] rd_data[2];
  logic [31:0] expected[32];
  integer checks=0, seed=32'h1301;
  register_file u_dut(.clk_i(clk),.rs_addr_i(rs_addr),.rs_data_o(rs_data),
    .we_i(we),.rd_addr_i(rd_addr),.rd_data_i(rd_data));
  task automatic check_reads;
    logic [31:0] e;
    for(int r=0;r<4;r++) begin
      e=rs_addr[r]==0 ? 0:expected[rs_addr[r]];
      for(int w=0;w<2;w++)
        if(we[w] && rd_addr[w]!=0 && rd_addr[w]==rs_addr[r]) e=rd_data[w];
      if(rs_data[r] !== e) $fatal(1,"RF read r=%d addr=%d got=%h expected=%h",r,rs_addr[r],rs_data[r],e);
      checks++;
    end
  endtask
  task automatic edge_write;
    @(posedge clk);
    for(int w=0;w<2;w++) if(we[w] && rd_addr[w]!=0) expected[rd_addr[w]]=rd_data[w];
    #1; check_reads();
  endtask
  initial begin
    expected[0]=0;
    for(int r=0;r<4;r++) rs_addr[r]=0;
    rd_addr[0]=0; rd_addr[1]=0; rd_data[0]=0; rd_data[1]=0;
    #1; check_reads(); // only x0 is initialized by contract
    // Architecturally initialize all other GPRs through actual write ports.
    for(int r=1;r<32;r++) begin
      @(negedge clk); we=1; rd_addr[0]=5'(r); rd_data[0]=32'h12340000+32'(r);
      rs_addr[0]=5'(r); rs_addr[1]=0; rs_addr[2]=5'(r); rs_addr[3]=0;
      #1; check_reads(); // pre-edge bypass
      edge_write();
    end
    for(int n=0;n<500;n++) begin
      @(negedge clk);
      we=2'($random(seed)); rd_addr[0]=5'($random(seed)); rd_addr[1]=5'($random(seed));
      if(rd_addr[0]!=0 && rd_addr[0]==rd_addr[1]) rd_addr[1]=0;
      rd_data[0]=$random(seed); rd_data[1]=$random(seed);
      for(int r=0;r<4;r++) rs_addr[r]=5'($random(seed));
      rs_addr[0]=rd_addr[0]; rs_addr[1]=rd_addr[1]; rs_addr[2]=0;
      #1; check_reads(); edge_write();
    end
    @(negedge clk); we=3; rd_addr[0]=0; rd_addr[1]=0;
    rd_data[0]=32'hffffffff; rd_data[1]=32'hdeadbeef;
    for(int r=0;r<4;r++) rs_addr[r]=0;
    #1; check_reads(); edge_write();
    if($test$plusargs("negative")) begin
      @(negedge clk); we=3; rd_addr[0]=5; rd_addr[1]=5;
      @(posedge clk); #1; $fatal(1,"RF missing collision assertion");
    end
    $display("V2_PASS checks=%0d",checks); $finish;
  end
endmodule
