`timescale 1ns/1ps
// Literal interface expectations for current 4-block/N1/registered-credit IF.
// No queue/count internals are read to derive expected occupancy or data.
module tb_fetch_conflicts;
  logic clk=0, rst=1, flush=0, stop=0, qr=0, sv=0, sid=0;
  always #5 clk=~clk;
  logic [31:0] redirect=0;
  logic [63:0] data=0;
  logic [1:0] consume=0;
  wire qv,qid,sr,drained;
  wire [31:0] addr,pc[2],insn[2],nextpc[2],predict_pc;
  wire [1:0] valid,error_bits;
  integer checks=0,overlap=0,full=0;
  fetch_unit #(.Blocks(4),.Outstanding(1),.UseConsumeCredit(0)) u_dut(.rsp_pf_i(2'b0),
    .clk_i(clk),.rst_i(rst),.flush_i(flush),.stop_i(stop),.redirect_pc_i(redirect),
    .req_valid_o(qv),.req_ready_i(qr),.req_addr_o(addr),.req_id_o(qid),
    .rsp_valid_i(sv),.rsp_ready_o(sr),.rsp_id_i(sid),.rsp_data_i(data),.rsp_error_i(2'b00),
    .consume_i(consume),.predict_taken_i(1'b0),.predict_slot_i(1'b0),.predict_target_i(32'b0),
    .word_valid_o(valid),.word_error_o(error_bits),.word_pc_o(pc),.word_insn_o(insn),
    .word_next_o(nextpc),.predict_pc_o(predict_pc),.drained_o(drained));
  task automatic tick; @(posedge clk);#1;endtask
  task automatic request(input [31:0] expected);
    @(negedge clk);qr=1;#1;
    if(!qv || addr!==expected) $fatal(1,"IF literal request address/credit");
    sid=qid;tick();@(negedge clk);qr=0;checks++;
  endtask
  task automatic response(input [63:0] value);
    sv=1;data=value;#1;if(!sr) $fatal(1,"IF reserved response stalled");
    tick();@(negedge clk);sv=0;checks++;
  endtask
  initial begin
    repeat(2) @(negedge clk);rst=0;
    request(0);response(64'h0000002200000011);
    request(8);response(64'h0000004400000033);
    request(16);
    // An asserted new-request READY does not authorize a flush-edge accept.
    flush=1;redirect=32'h200;sv=1;data='1;qr=1;consume=2;#1;
    if(qv || valid!=0 || !sr) $fatal(1,"IF flush priority versus handover");
    overlap++;tick();@(negedge clk);flush=0;sv=0;consume=0;qr=0;#1;
    if(valid!=0 || !drained) $fatal(1,"IF old response survived Flush");
    request(32'h200);response(64'h000000bb000000aa);
    if(valid!=3 || pc[0]!==32'h200 || insn[0]!==32'haa || insn[1]!==32'hbb)
      $fatal(1,"IF stale payload/PC polluted new path");checks++;
    request(32'h208);response(64'h000000dd000000cc);
    request(32'h210);response(64'h000000ff000000ee);
    request(32'h218);response(64'h0000011100000100);
    repeat(3) begin tick();if(qv) $fatal(1,"IF over-reserved full FIFO");full++;end
    @(negedge clk);consume=1;tick();@(negedge clk);consume=0;#1;
    if(qv || pc[0]!==32'h204 || pc[1]!==32'h208 || insn[0]!==32'hbb || insn[1]!==32'hcc)
      $fatal(1,"IF half-block credit/cross-block ordering");checks++;
    consume=1;tick();@(negedge clk);consume=0;#1;
    if(!qv || addr!==32'h220) $fatal(1,"IF credit not released after two words");checks++;
    if($test$plusargs("control_bad_response")) begin
      // No outstanding response exists; independent protocol negative control.
      sv=1;sid=0;tick();$fatal(1,"IF checker accepted duplicate response");
    end
    $display("V2_IF_CONFLICT flush_old_response=%0d full_backpressure=%0d half_block=1",overlap,full);
    $display("V2_PASS checks=%0d",checks);$finish;
  end
  initial begin #20000;$fatal(1,"IF conflict timeout");end
endmodule
