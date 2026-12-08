`timescale 1ns/1ps
// Actual installed DRM models. Literal words/Owners and pin-level accept counts;
// no internal LSU/RAM state is used to compute the expected memory contents.
module tb_lsu_vendor_turnover;
 logic clk=0;always #5 clk=~clk;
 logic rst=1,valid=0,write_req=0,authorized=1,kill=0,done_ready=1;
 logic [2:0] owner=0,fn=2,kill_owner=0;
 logic [31:0] addr=0,data=0;
 wire ready,done,busy,fault;wire [2:0] completed;wire [31:0] value,tval,raw_value;wire [4:0] cause;
 wire qv,qr,qw,rv,rr,re;wire [31:0] qa,qd,rd;wire [3:0] qm;wire [1:0] qs;wire [2:0] qo,ro;
 logic gate_response=1,gate_accept=1;
 wire [2:0] checked_ro=$test$plusargs("bad_response_owner") ? ro^3'b001:ro;
 wire ram_qr,ram_rv,ram_rr;
 logic iv=0,iid=0,irsp_ready=1,sync=0;
 logic [31:0] ia=0;
 wire ir,irov,iro_id,ack;wire [63:0] idata;wire [1:0] ierr;
 integer accepts=0,responses=0,stores=0,checks=0,overlaps=0,collision_checks=0,errors=0;
 logic d_pending=0;logic [2:0] expected_owner=0;
 GTP_GRS GRS_INST(.GRS_N(1'b1));
 assign qr=ram_qr&&gate_accept;assign rv=ram_rv&&gate_response;assign ram_rr=rr&&gate_response;
 lsu u_lsu(.clk_i(clk),.rst_i(rst),.valid_i(valid),.rsp_pf_i(1'b0),.write_i(write_req),.authorized_i(authorized),
  .kill_i(kill),.owner_i(owner),.function_i(fn),.kill_owner_i(kill_owner),.addr_i(addr),.data_i(data),
  .ready_o(ready),.done_o(done),.busy_o(busy),.fault_o(fault),.done_ready_i(done_ready),
  .done_owner_o(completed),.value_o(value),.tval_o(tval),.raw_value_o(raw_value),.cause_o(cause),
  .req_valid_o(qv),.req_ready_i(qr),.req_write_o(qw),.req_addr_o(qa),.req_data_o(qd),
  .req_mask_o(qm),.req_size_o(qs),.req_owner_o(qo),.rsp_valid_i(rv),.rsp_ready_o(rr),
  .rsp_owner_i(checked_ro),.rsp_data_i(rd),.rsp_error_i(re));
 pango_exec_ram #(.Bytes(8192),.Base(0),.InitLow(""),.InitHigh("")) u_ram(
  .clk_i(clk),.rst_i(rst),.i_valid_i(iv),.i_ready_o(ir),.i_addr_i(ia),.i_id_i(iid),
  .i_valid_o(irov),.i_ready_i(irsp_ready),.i_data_o(idata),.i_error_o(ierr),.i_id_o(iro_id),
  .d_valid_i(qv&&gate_accept),.d_ready_o(ram_qr),.d_addr_i(qa),.d_data_i(qd),.d_write_i(qw),.d_mask_i(qm),
  .d_owner_i(qo),.d_valid_o(ram_rv),.d_ready_i(ram_rr),.d_data_o(rd),.d_error_o(re),.d_owner_o(ro),.sync_i(sync),.sync_o(ack));
 always @(posedge clk)if(!rst)begin
  if(rv&&rr)begin
   if(!d_pending||ro!==expected_owner)$fatal(1,"Vendor old response/Owner identity");
   d_pending=0;responses++;
  end
  if(qv&&qr)begin
   if(d_pending)$fatal(1,"Vendor more than one accepted transaction");
   d_pending=1;expected_owner=qo;accepts++;if(qw)stores++;
   if(rv&&rr)overlaps++;

  end
 end
 task automatic tick;@(posedge clk);#1;endtask
 task automatic submit(input logic wr,input [31:0] a,d,input [2:0] tag);
  @(negedge clk);valid=1;write_req=wr;addr=a;data=d;owner=tag;fn=2;
  #1;if(!ready)$fatal(1,"Vendor LSU new input not ready");tick();@(negedge clk);valid=0;
 endtask
 task automatic complete(input [2:0] tag,input [31:0] wanted,input logic err);
  #1;if(!done||completed!==tag||fault!==err||(!err&&!write_req&&value!==wanted))$fatal(1,"Vendor completion literal/data");
  if(err)begin errors++;if(cause!=7||tval!==32'h3000)$fatal(1,"Vendor Store error fields");end
  tick();@(negedge clk);checks++;
 endtask
 initial begin
  repeat(3)@(negedge clk);rst=0;
  submit(1,32'h100,32'h11223344,1);
  if($test$plusargs("bad_store_cancel"))begin kill=1;kill_owner=1;tick();$fatal(1,"accepted Store cancellation was not rejected");end
  complete(1,0,0);
  submit(1,32'h104,32'h55667788,2);complete(2,0,0);
  gate_response=0;submit(0,32'h100,0,3);
  // Hold a real accepted I response before simultaneous D write/I read collision.
  iv=1;ia=32'h100;iid=0;irsp_ready=0;#1;if(!ir)$fatal(1,"Vendor initial I accept");tick();
  @(negedge clk);iv=0;#1;
  if(!irov||idata!==64'h5566778811223344)$fatal(1,"Vendor held I original bytes");
  valid=1;owner=4;addr=32'h104;data=32'haabbccdd;write_req=1;iv=1;iid=1;irsp_ready=1;gate_response=1;#1;
  if(!done||completed!=3||value!==32'h11223344||!qv||!qr||qo!=4||ir)
   $fatal(1,"Vendor turnover/collision priority");
  if(idata!==64'h5566778811223344)$fatal(1,"Vendor accepted old I changed by new D write");collision_checks++;
  tick();@(negedge clk);valid=0;#1;
  if(!done||completed!=4||fault||!ir)$fatal(1,"Vendor replacement completion or I retry lost");
  tick();@(negedge clk);iv=0;#1;
  if(!irov||iro_id!=1||ierr||idata!==64'haabbccdd11223344)$fatal(1,"Vendor refetched instruction not visible");checks++;
  tick();@(negedge clk);
  // Byte enable survives turnover and response backpressure without repeat accept.
  gate_response=0;submit(0,32'h100,0,5);
  valid=1;owner=6;addr=32'h101;data=32'hff;fn=0;write_req=1;gate_response=1;gate_accept=0;#1;
  if(!done||completed!=5||!ready||qr)$fatal(1,"Vendor response/held request boundary");tick();
  @(negedge clk);valid=0;gate_response=0;
  repeat(3)begin tick();if(!qv||qo!=6||qa!==32'h101||qm!==4'b0010||qd!==32'h0000ff00)$fatal(1,"Vendor stalled Store payload");checks++;end
  @(negedge clk);gate_accept=1;tick();@(negedge clk);#1;
  if(done||qv)$fatal(1,"Vendor Store premature/duplicate response");
  repeat(3)begin tick();if(qv||done)$fatal(1,"Vendor accepted Store repeated during response hold");checks++;end
  @(negedge clk);gate_response=1;complete(6,0,0);
  submit(0,32'h100,0,7);complete(7,32'h1122ff44,0);
  // Error is zero-effect and MUST suppress new request turnover.
  gate_response=0;submit(1,32'h3000,32'hbad0bad0,0);
  valid=1;owner=1;addr=32'h100;data=32'hdeadbeef;write_req=1;gate_response=1;#1;
  if(!done||!fault||ready||qv)$fatal(1,"Vendor error allowed younger Store");
  valid=0;complete(0,0,1);
  submit(0,32'h100,0,2);complete(2,32'h1122ff44,0);
  sync=1;#1;if(ack)$fatal(1,"Vendor FENCE ack combinational");tick();
  @(negedge clk);#1;if(!ack||busy||d_pending)$fatal(1,"Vendor FENCE.I drain visibility");checks++;
  sync=0;tick();@(negedge clk);
  if(accepts!=responses||d_pending||stores!=5||overlaps!=1||collision_checks!=1||errors!=1)
   $fatal(1,"Vendor nonzero accounting accept=%0d rsp=%0d store=%0d overlaps=%0d",accepts,responses,stores,overlaps);
  $display("V2_VENDOR_TURNOVER accepts=%0d responses=%0d stores=%0d overlaps=%0d collision=%0d errors=%0d",accepts,responses,stores,overlaps,collision_checks,errors);
  $display("V2_PASS checks=%0d",checks);$finish;
 end
 initial begin #30000;$fatal(1,"Vendor LSU turnover timeout");end
endmodule
