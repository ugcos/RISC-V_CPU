`timescale 1ns/1ps
module tb_fetch_unit;
  parameter integer Blocks=2, Outstanding=1;
  parameter bit UseConsumeCredit=1;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1, flush=0, stop_fetch=0;
  logic [31:0] redirect=0;
  wire req_valid, rsp_ready, req_id;
  wire [31:0] req_addr;
  logic req_ready=0, rsp_valid=0, rsp_id=0;
  logic [63:0] rsp_data=0;
  logic [1:0] rsp_error=0, consume=0;
  wire [1:0] word_valid, word_error;
  wire [31:0] word_pc[2], word_insn[2],word_next[2],predict_pc;
  wire drained;
  integer checks=0;
  fetch_unit #(.Blocks(Blocks),.Outstanding(Outstanding),.UseConsumeCredit(UseConsumeCredit)) u_dut(.rsp_pf_i(2'b0),
    .clk_i(clk),.rst_i(rst),.flush_i(flush),.redirect_pc_i(redirect),
    .stop_i(stop_fetch),.req_valid_o(req_valid),.req_ready_i(req_ready),
    .req_addr_o(req_addr),.req_id_o(req_id),.rsp_valid_i(rsp_valid),
    .rsp_ready_o(rsp_ready),.rsp_id_i(rsp_id),.rsp_data_i(rsp_data),
    .rsp_error_i(rsp_error),.consume_i(consume),.word_valid_o(word_valid),
    .predict_taken_i(1'b0),.predict_slot_i(1'b0),.predict_target_i(32'b0),
    .word_pc_o(word_pc),.word_insn_o(word_insn),.word_error_o(word_error),
    .word_next_o(word_next),.predict_pc_o(predict_pc),.drained_o(drained));
  task automatic tick; @(posedge clk); #1; endtask
  task automatic accept(input [31:0] addr, output logic id);
    @(negedge clk); req_ready=1; #1;
    if(!req_valid || req_addr!==addr) $fatal(1,"fetch request addr=%h expected=%h valid=%b",req_addr,addr,req_valid);
    id=req_id; tick(); @(negedge clk); req_ready=0; checks++;
  endtask
  task automatic respond(input logic id, input [63:0] data, input [1:0] error_bits);
    rsp_valid=1; rsp_id=id; rsp_data=data; rsp_error=error_bits;
    #1; if(!rsp_ready) $fatal(1,"response cannot drain");
    tick(); @(negedge clk); rsp_valid=0; checks++;
  endtask
  task automatic head(input [1:0] valid_bits, input [31:0] pc0,ins0,pc1,ins1,input [1:0] errors);
    #1;
    if(word_valid!==valid_bits) $fatal(1,"word valid got=%b expected=%b",word_valid,valid_bits);
    if(valid_bits[0] && (word_pc[0]!==pc0 || word_insn[0]!==ins0 || word_error[0]!==errors[0])) $fatal(1,"head0");
    if(valid_bits[1] && (word_pc[1]!==pc1 || word_insn[1]!==ins1 || word_error[1]!==errors[1]))
      $fatal(1,"head1 pc=%h want=%h insn=%h want=%h error=%b want=%b",word_pc[1],pc1,word_insn[1],ins1,word_error[1],errors[1]);
    if(valid_bits[0] && word_next[0]!==pc0+4) $fatal(1,"sequential next0");
    if(valid_bits[1] && word_next[1]!==pc1+4) $fatal(1,"sequential next1");
    checks++;
  endtask
  logic id0,id1;
  initial begin
    repeat(2) @(negedge clk); rst=0;
    accept(0,id0); respond(id0,64'h2222222211111111,2'b10);
    head(3,0,32'h11111111,4,32'h22222222,2'b10);
    // One consumption leaves high half; next response permits cross-block pair.
    consume=1; tick(); @(negedge clk); consume=0;
    accept(8,id0); respond(id0,64'h4444444433333333,0);
    head(3,4,32'h22222222,8,32'h33333333,1);
    repeat(3) begin tick(); head(3,4,32'h22222222,8,32'h33333333,1); end
    consume=2; tick(); @(negedge clk); consume=0;
    head(1,12,32'h44444444,0,0,0);
    // Outstanding old response must drain after flush, without poisoning new PC.
    accept(16,id0);
    flush=1; redirect=32'h104; consume=0; tick();
    @(negedge clk); flush=0;
    head(0,0,0,0,0,0);
    respond(id0,64'hbad0bad0bad1bad1,3);
    head(0,0,0,0,0,0);
    accept(32'h100,id0); respond(id0,64'haaaaaaaa55555555,1);
    head(1,32'h104,32'haaaaaaaa,0,0,0);
    // Flush beats response, request accept and consumption on the same edge.
    accept(32'h108,id0);
    flush=1; redirect=32'h200; rsp_valid=1; rsp_id=id0; rsp_data='1;
    tick(); @(negedge clk); flush=0; rsp_valid=0;
    head(0,0,0,0,0,0);
    accept(32'h200,id0);
    // Registered-latency-one adapter: old response + next request every edge.
    @(negedge clk); req_ready=1;
    for(int n=0;n<24;n++) begin
      rsp_valid=1; rsp_id=id0; rsp_data={32'(2*n+1),32'(2*n)}; rsp_error=0;
      consume=n==0 ? 0:2;
      #1;
      if(!req_valid || req_addr!==32'h208+32'(n*8)) $fatal(1,"K=1 lost at %d",n);
      id1=req_id; tick(); id0=id1;
      head(3,32'h200+32'(n*8),32'(2*n),32'h204+32'(n*8),32'(2*n+1),0);
      @(negedge clk);
    end
    req_ready=0; consume=0; stop_fetch=1;
    respond(id0,64'hfedcba9876543210,0);
    // Full FIFO: request must backpressure, output remains stable.
    repeat(4) begin tick(); if(req_valid) $fatal(1,"stop fetch ignored"); checks++; end
    flush=1; redirect=32'h300; tick(); @(negedge clk); flush=0; stop_fetch=0;
    if(Outstanding==2) begin
      accept(32'h300,id0); accept(32'h308,id1);
      respond(id0,64'h0000000200000001,0);
      respond(id1,64'h0000000400000003,0);
      head(3,32'h300,1,32'h304,2,0);
      consume=2; tick(); @(negedge clk); consume=0;
      head(3,32'h308,3,32'h30c,4,0);
    end
    $display("V2_PASS checks=%0d",checks); $finish;
  end
  initial begin #20000; $fatal(1,"timeout"); end
endmodule

module tb_fetch_unit_n2;
  tb_fetch_unit #(.Blocks(4),.Outstanding(2)) u_test();
endmodule

module tb_fetch_unit_registered_credit;
  tb_fetch_unit #(.Blocks(4),.Outstanding(1),.UseConsumeCredit(0)) u_test();
endmodule
