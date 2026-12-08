`timescale 1ns/1ps
module tb_lsu_turnover;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1,valid=0,write_req=0,authorized=0,kill=0;
  logic [2:0] owner=0,funct=0,kill_owner=0;
  logic [31:0] addr=0,data=0;
  wire ready,done,busy,fault;
  wire [2:0] done_owner;
  wire [4:0] cause;
  wire [31:0] value,tval;
  logic done_ready=0, bus_ready=0,rsp_valid=0,rsp_error=0;
  logic [31:0] rsp_data=0;
  logic [2:0] rsp_owner=0;
  wire bus_valid,bus_write,rsp_ready;
  wire [31:0] bus_addr,bus_data;
  wire [3:0] bus_mask;
  wire [1:0] bus_size;
  wire [2:0] bus_owner;
  integer checks=0,accepts=0;
  lsu u_dut(.clk_i(clk),.rst_i(rst),.valid_i(valid),.rsp_pf_i(1'b0),.ready_o(ready),
    .owner_i(owner),.write_i(write_req),.function_i(funct),.addr_i(addr),.data_i(data),
    .authorized_i(authorized),.kill_i(kill),.kill_owner_i(kill_owner),
    .done_o(done),.done_ready_i(done_ready),.done_owner_o(done_owner),
    .value_o(value),.raw_value_o(),.fault_o(fault),.cause_o(cause),.tval_o(tval),.busy_o(busy),
    .req_valid_o(bus_valid),.req_ready_i(bus_ready),.req_addr_o(bus_addr),
    .req_write_o(bus_write),.req_data_o(bus_data),.req_mask_o(bus_mask),
    .req_size_o(bus_size),.req_owner_o(bus_owner),.rsp_valid_i(rsp_valid),
    .rsp_ready_o(rsp_ready),.rsp_owner_i(rsp_owner),.rsp_data_i(rsp_data),.rsp_error_i(rsp_error));
  always @(posedge clk) if(bus_valid && bus_ready) accepts++;

  task automatic tick;@(posedge clk);#1;endtask
  task automatic old_request;
    @(negedge clk);valid=1;authorized=1;bus_ready=1;done_ready=1;
    owner=1;addr=32'h100;data=0;write_req=0;funct=2;
    #1;if(!ready||!bus_valid||bus_owner!=1)$fatal(1,"old request not accepted");tick();
    @(negedge clk);valid=0;bus_ready=0;
  endtask
  task automatic reset_unit;
    @(negedge clk);rst=1;valid=0;rsp_valid=0;kill=0;bus_ready=0;tick();
    @(negedge clk);rst=0;
  endtask
  initial begin
    repeat(2)@(negedge clk);rst=0;
    // Literal old/new Owner/data values, independent of state enum/implementation.
    old_request();
    rsp_valid=1;rsp_owner=1;rsp_data=32'h12345678;rsp_error=0;
    valid=1;owner=2;addr=32'h104;write_req=1;data=32'habcd1234;bus_ready=1;#1;
    if(!done||done_owner!=1||value!==32'h12345678||fault)$fatal(1,"old response identity changed");
    if(!ready||!bus_valid||bus_owner!=2||bus_addr!==32'h104||bus_data!==32'habcd1234||!bus_write)
      $fatal(1,"turnover must accept independent authorized next transaction");
    tick();@(negedge clk);valid=0;rsp_valid=0;bus_ready=0;#1;
    if(done||!busy||bus_valid)$fatal(1,"turnover duplicate/early completion");checks++;
    rsp_valid=1;rsp_owner=2;rsp_data=0;#1;
    if(!done||done_owner!=2||fault)$fatal(1,"new transaction lost");tick();
    @(negedge clk);rsp_valid=0;if(busy)$fatal(1,"new response did not drain");checks++;
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;rsp_error=1;valid=1;owner=2;addr=32'h104;authorized=1;bus_ready=1;#1;
    if(ready||bus_valid||!done||!fault||done_owner!=1)$fatal(1,"fault allowed replacement side effect");checks++;
    tick();@(negedge clk);valid=0;rsp_valid=0;rsp_error=0;
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;rsp_error=0;valid=1;owner=2;addr=32'h104;authorized=0;bus_ready=1;#1;
    if(bus_valid)$fatal(1,"unauthorized replacement reached bus");
    tick();@(negedge clk);valid=0;rsp_valid=0;#1;
    if(!busy||bus_valid)$fatal(1,"replacement holding lost");checks++;
    authorized=1;#1;if(!bus_valid||bus_owner!=2)$fatal(1,"held replacement not available");
    tick();@(negedge clk);bus_ready=0;rsp_valid=1;rsp_owner=2;tick();
    @(negedge clk);rsp_valid=0;
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;rsp_data=32'h76543210;valid=1;owner=2;addr=32'h104;
    authorized=1;bus_ready=1;done_ready=0;#1;
    if(ready||bus_valid||!done||value!==32'h76543210)$fatal(1,"old completion backpressure overwritten");checks++;
    tick();@(negedge clk);valid=0;rsp_valid=0;done_ready=1;tick();
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;valid=1;owner=2;addr=32'h104;kill=1;kill_owner=1;#1;
    if(ready||bus_valid||done)$fatal(1,"old kill allowed replacement");checks++;
    tick();@(negedge clk);valid=0;rsp_valid=0;kill=0;
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;valid=1;owner=2;addr=32'h103;write_req=1;funct=0;data=32'haa;#1;
    if(!ready||!bus_valid||bus_owner!=2||bus_mask!==4'b1000||bus_data!==32'haa000000)$fatal(1,"turnover byte lane/shift");checks++;
    tick();@(negedge clk);valid=0;rsp_valid=0;bus_ready=0;
    rsp_valid=1;rsp_owner=2;tick();@(negedge clk);rsp_valid=0;
    reset_unit();old_request();
    rsp_valid=1;rsp_owner=1;valid=1;owner=2;addr=32'h103;write_req=1;authorized=1;bus_ready=1;#1;
    if(!done||bus_valid||!ready)$fatal(1,"misaligned next request hit bus");
    tick();@(negedge clk);valid=0;rsp_valid=0;#1;
    if(!done||!fault||done_owner!=2||cause!=6||tval!==32'h103)$fatal(1,"misaligned replacement fault lost");checks++;
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #10000;$fatal(1,"turnover test timeout");end
endmodule
