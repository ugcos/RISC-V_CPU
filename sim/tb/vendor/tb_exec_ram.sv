`timescale 1ns/1ps
module tb_exec_ram;
  logic clk=0;
  always #5 clk=~clk;
  GTP_GRS GRS_INST(.GRS_N(1'b1));
  logic rst=1,iv=0,ir=0,iid=0,dv=0,dr=0,dw=0,sync=0;
  logic [31:0] ia=0,da=0,wd=0;
  logic [3:0] mask=0;
  logic [2:0] owner=0;
  wire iq,ov,oid,dq,dov,de,ack;
  wire [63:0] idata;
  wire [1:0] ie;
  wire [31:0] rdata;
  wire [2:0] ro;
  integer checks=0,writes=0;
  pango_exec_ram #(.InitLow("ram-low.hex"),.InitHigh("ram-high.hex")) u_dut(
    .clk_i(clk),.rst_i(rst),.i_valid_i(iv),.i_ready_o(iq),.i_addr_i(ia),.i_id_i(iid),
    .i_valid_o(ov),.i_ready_i(ir),.i_data_o(idata),.i_error_o(ie),.i_id_o(oid),
    .d_valid_i(dv),.d_ready_o(dq),.d_addr_i(da),.d_data_i(wd),.d_write_i(dw),.d_mask_i(mask),
    .d_owner_i(owner),.d_valid_o(dov),.d_ready_i(dr),.d_data_o(rdata),.d_error_o(de),.d_owner_o(ro),
    .sync_i(sync),.sync_o(ack));
  always @(posedge clk) if(dv&&dq&&dw&&!de) writes++;
  task automatic tick;@(posedge clk);#1;endtask
  task automatic read_i(input [31:0] address,input [63:0] expected);
    @(negedge clk);iv=1;ia=address;iid=~iid;
    #1;if(!iq) $fatal(1,"I accept");tick();
    if(!ov||idata!==expected||ie!=0||oid!==iid) $fatal(1,"I init/data latency got=%h expected=%h",idata,expected);
    @(negedge clk);iv=0;
    repeat(3) begin tick();if(!ov||idata!==expected||oid!==iid) $fatal(1,"I holding");checks++;end
    @(negedge clk);ir=1;tick();@(negedge clk);ir=0;checks++;
  endtask
  task automatic access_d(input logic wr,input [31:0] address,data,input [3:0] be,input logic err,input [31:0] expected);
    @(negedge clk);dv=1;dw=wr;da=address;wd=data;mask=be;owner=owner+1'b1;
    #1;if(!dq) $fatal(1,"D accept");tick();
    if(!dov||de!==err||ro!==owner||(!wr&&!err&&rdata!==expected)) $fatal(1,"D data/error");
    @(negedge clk);dv=0;
    repeat(2) begin tick();if(!dov||de!==err||ro!==owner) $fatal(1,"D holding");checks++;end
    @(negedge clk);dr=1;tick();@(negedge clk);dr=0;checks++;
  endtask
  initial begin
    repeat(2) @(negedge clk);rst=0;
    read_i(0,64'h89abcdef01234567);
    access_d(0,0,0,0,0,32'h01234567);access_d(0,4,0,0,0,32'h89abcdef);
    access_d(1,0,32'haabbccdd,4'b0101,0,0);
    access_d(1,4,32'h12345678,4'b1010,0,0);
    read_i(0,64'h12ab56ef01bb45dd);
    access_d(1,32'h2000,32'hffffffff,15,1,0);
    read_i(0,64'h12ab56ef01bb45dd);
    // Same-row store wins only the unaccepted physical sample; I retries.
    @(negedge clk);iv=1;ia=0;dv=1;da=4;dw=1;mask=15;wd=32'hdeadbeef;
    #1;if(iq||!dq) $fatal(1,"same-row collision not excluded");tick();
    @(negedge clk);dv=0;dr=1;
    #1;if(!iq) $fatal(1,"I retry after write");tick();
    if(!ov||idata!==64'hdeadbeef01bb45dd) $fatal(1,"I/D visibility");checks++;
    @(negedge clk);iv=0;ir=1;tick();@(negedge clk);ir=0;dr=0;
    sync=1;#1;
    if(ack) $fatal(1,"sync ack must not combinationally feed CPU control");checks++;
    tick();if(!ack) $fatal(1,"registered real sync ack after visibility/drain");checks++;
    // Actual RAM output sampled every edge: sustained II=1 / K=1.
    sync=0;iv=1;ir=1;ia=0;
    repeat(20) begin #1;if(!iq) $fatal(1,"RAM K1");tick();if(!ov||idata!==64'hdeadbeef01bb45dd) $fatal(1,"RAM stream");checks++;@(negedge clk);end
    iv=0;tick();@(negedge clk);ir=0;rst=1;tick();@(negedge clk);rst=0;
    read_i(0,64'hdeadbeef01bb45dd);
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #30000;$fatal(1,"timeout");end
endmodule
