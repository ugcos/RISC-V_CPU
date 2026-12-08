`timescale 1ns/1ps
module tb_operand_resolver;
  logic [4:0] rs[4], rd[6];
  logic [31:0] rf[4], data[6];
  logic [2:0] tags[6];
  logic [5:0] valid=0, complete=0, fault=0;
  wire [3:0] ready,bound;
  wire [2:0] owner[4];
  wire [31:0] value[4];
  integer checks=0;
  operand_resolver u_dut(.source_addr_i(rs),.rf_value_i(rf),
    .producer_valid_i(valid),.producer_ready_i(complete),.producer_fault_i(fault),
    .producer_rd_i(rd),.producer_owner_i(tags),.producer_value_i(data),
    .ready_o(ready),.bound_o(bound),.owner_o(owner),.value_o(value));
  task automatic check;
    integer youngest;
    logic expected_ready;
    logic [31:0] expected_value;
    #1;
    for(int s=0;s<4;s++) begin
      // Independent priority: scan young->old and stop on FIRST match.
      youngest=-1;
      if(rs[s]!=0) for(int p=5;p>=0;p--)
        if(youngest<0 && valid[p] && rd[p]!=0 && rd[p]==rs[s]) youngest=p;
      expected_ready=youngest<0 ? 1'b1:(complete[youngest]&&!fault[youngest]);
      expected_value=rs[s]==0 ? 0:rf[s];
      if(youngest>=0) expected_value=expected_ready ? data[youngest]:32'b0;
      if(ready[s]!==expected_ready || bound[s] !== (youngest>=0) || value[s]!==expected_value)
        $fatal(1,"resolver latest writer ready/value s=%d",s);
      if(youngest>=0 && owner[s]!==tags[youngest]) $fatal(1,"resolver stable owner");
      checks++;
    end
  endtask
  initial begin
    for(int s=0;s<4;s++) begin rs[s]=5; rf[s]=32'h1000+32'(s); end
    for(int p=0;p<6;p++) begin rd[p]=5; tags[p]=3'(p); data[p]=32'h2000+32'(p); end
    check();
    valid=6'b100001; complete=6'b000001; check(); // newer pending blocks old WB
    complete=6'b100001; check(); // newest result wins
    fault=6'b100000; check(); // fault never falls back
    valid=6'b000001; fault=0; check(); // suffix killed, old writer survives
    // All valid/readiness patterns with multiple same-name writers and x0.
    for(int v=0;v<64;v++) for(int c=0;c<64;c++) begin
      valid=6'(v); complete=6'(c); fault=0; rs[3]=0; check();
    end
    // Movement preserves owner identity, age is physical order not numeric tag.
    valid=6'b010000; complete=6'b010000; tags[4]=7; check();
    valid=6'b000100; complete=6'b000100; tags[2]=7; data[2]=data[4]; check();
    valid=6'b000001; complete=6'b000001; tags[0]=7; data[0]=data[4]; check();
    $display("V2_PASS checks=%0d",checks); $finish;
  end
endmodule
