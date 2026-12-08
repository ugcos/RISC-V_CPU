`timescale 1ns/1ps
module tb_lsu;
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
  task automatic tick; @(posedge clk); #1; endtask
  task automatic start(input logic wr,input [2:0] f,input [31:0] address,wd);
    @(negedge clk); valid=1; write_req=wr; funct=f; addr=address; data=wd;
    owner=owner+1'b1; authorized=0; kill=0; done_ready=0;
    #1; if(!ready) $fatal(1,"LSU not free"); tick(); @(negedge clk); valid=0;
  endtask
  task automatic finish(input [31:0] expected,input logic expected_fault,input [4:0] expected_cause);
    #1;
    if(!done || done_owner!==owner || fault!==expected_fault ||
       (!expected_fault && !write_req && value!==expected) ||
       (expected_fault && (cause!==expected_cause || tval!==addr)))
      $fatal(1,"LSU completion addr=%h got=%h expected=%h fault=%b cause=%d",addr,value,expected,fault,cause);
    repeat(2) begin tick(); if(!done || ready || bus_valid) $fatal(1,"LSU holding"); checks++; end
    @(negedge clk); done_ready=1; tick();
    if(done || busy) $fatal(1,"LSU completion duplicated");
    @(negedge clk); done_ready=0; checks++;
  endtask
  task automatic bus_cycle(input [31:0] read_data,input logic error_bit);
    repeat(3) begin tick(); if(bus_valid) $fatal(1,"unauthorized access"); checks++; end
    @(negedge clk); authorized=1;
    repeat(3) begin tick(); if(!bus_valid || bus_addr!==addr || bus_owner!==owner) $fatal(1,"bus payload/authorization"); checks++; end
    @(negedge clk); bus_ready=1; tick(); @(negedge clk); bus_ready=0;
    repeat(3) begin tick(); if(bus_valid || done) $fatal(1,"reaccept/early complete"); checks++; end
    @(negedge clk); rsp_valid=1; rsp_data=read_data; rsp_error=error_bit; rsp_owner=owner;
    #1;if(!rsp_ready) $fatal(1,"response blocked"); tick(); @(negedge clk); rsp_valid=0;
  endtask
  logic [31:0] expected;
  integer before_accept;
  initial begin
    repeat(2) @(negedge clk); rst=0;
    // No extra Send cycle when the oldest age-authorized request and bus are
    // both ready. Still no combinational completion, and exactly one accept.
    @(negedge clk);valid=1;write_req=0;funct=2;addr=32'h100;owner=1;authorized=1;bus_ready=1;
    #1;
    if(!ready||!bus_valid||bus_addr!==addr||bus_owner!==owner) $fatal(1,"authorized Idle request must accept directly");
    tick();@(negedge clk);valid=0;bus_ready=0;authorized=0;
    rsp_valid=1;rsp_owner=owner;rsp_data=32'h12345678;#1;
    if(!done||value!==32'h12345678||fault) $fatal(1,"accepted response must be available to oldest completion this edge");
    tick();@(negedge clk);rsp_valid=0;
    finish(32'h12345678,0,0);
    for(int f=0;f<8;f++) if(f==0||f==1||f==2||f==4||f==5) begin
      for(int offset=0;offset<4;offset++) begin
        before_accept=accepts; start(0,3'(f),32'h100+32'(offset),0);
        if((f==2 && offset!=0)||((f==1||f==5) && (offset%2)!=0)) begin
          finish(0,1,4); if(accepts!=before_accept) $fatal(1,"misaligned load accessed bus");
        end else begin
          bus_cycle(32'h80ff7f01,0);
          case(f)
            0:expected=32'($signed(8'(32'h80ff7f01>>(offset*8))));
            1:expected=offset==0 ? 32'h7f01:32'hffff80ff;
            2:expected=32'h80ff7f01;
            4:expected=(32'h80ff7f01>>(offset*8))&255;
            5:expected=offset==0 ? 32'h7f01:32'h80ff;
            default:expected=0;
          endcase
          finish(expected,0,0);
        end
      end
    end
    for(int f=0;f<3;f++) for(int offset=0;offset<4;offset++) begin
      before_accept=accepts; start(1,3'(f),32'h100+32'(offset),32'h12345678);
      if((f==2&&offset!=0)||(f==1&&(offset%2)!=0)) begin
        finish(0,1,6); if(accepts!=before_accept) $fatal(1,"misaligned store accessed bus");
      end else begin
        authorized=1; #1;
        if(!bus_write || bus_mask!==4'(((1<<(1<<f))-1)<<offset) ||
           bus_data!==(32'h12345678<<(offset*8)) || bus_size!==2'(f)) $fatal(1,"store lanes");
        authorized=0; bus_cycle(0,0); finish(0,0,0);
        if(accepts!=before_accept+1) $fatal(1,"store side effect count"); checks++;
      end
    end
    start(0,2,32'h200,0); bus_cycle(0,1); finish(0,1,5);
    start(1,2,32'h200,0); bus_cycle(0,1); finish(0,1,7);
    // Unaccepted cancelled load: no access. Accepted load: exactly one drain.
    start(0,2,32'h200,0); kill=1; kill_owner=owner; tick();
    @(negedge clk);kill=0;if(busy||done||bus_valid) $fatal(1,"cancel unaccepted");checks++;
    start(0,2,32'h200,0); authorized=1;bus_ready=1;tick();
    @(negedge clk);bus_ready=0;kill=1;kill_owner=owner;tick();
    @(negedge clk);kill=0;rsp_valid=1;rsp_owner=owner;rsp_data='1;
    tick();@(negedge clk);rsp_valid=0;
    if(busy||done) $fatal(1,"cancelled accepted load did not drain");checks++;
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #50000;$fatal(1,"timeout");end
endmodule
