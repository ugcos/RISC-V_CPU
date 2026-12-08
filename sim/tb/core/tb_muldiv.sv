`timescale 1ns/1ps
module tb_muldiv;
  parameter bit FastMultiply=1;
  logic clk=0;
  always #5 clk=~clk;
  logic rst=1, req_valid=0, rsp_ready=0, kill_valid=0;
  logic [2:0] owner=0, op=0, kill_owner=0;
  logic [31:0] a=0,b=0;
  wire req_ready,rsp_valid,busy,div_block;
  wire [2:0] rsp_owner;
  wire [31:0] result;
  integer checks=0, seed=32'h1601;
  integer held_checks=0, wrong_owner_checks=0, same_edge_kills=0;
  muldiv #(.FastMultiply(FastMultiply)) u_dut(.clk_i(clk),.rst_i(rst),.req_valid_i(req_valid),.req_ready_o(req_ready),
    .req_owner_i(owner),.req_op_i(op),.req_a_i(a),.req_b_i(b),.rsp_valid_o(rsp_valid),
    .rsp_ready_i(rsp_ready),.rsp_owner_o(rsp_owner),.rsp_result_o(result),
    .kill_valid_i(kill_valid),.kill_owner_i(kill_owner),.busy_o(busy),.div_block_o(div_block));
  function automatic [31:0] expected(input [2:0] operation, input [31:0] x,y);
    logic signed [63:0] sx,sy,product;
    logic [63:0] ux,uy,up;
    sx={{32{x[31]}},x}; sy={{32{y[31]}},y}; ux={32'b0,x}; uy={32'b0,y};
    case(operation)
      0:begin up=ux*uy; return up[31:0]; end
      1:begin product=sx*sy; return product[63:32]; end
      2:begin product=sx*$signed(uy); return product[63:32]; end
      3:begin up=ux*uy; return up[63:32]; end
      4:begin
        if(y==0) return 32'hffffffff;
        if(x==32'h80000000 && y==32'hffffffff) return x;
        return 32'(sx/sy);
      end
      5:return y==0 ? 32'hffffffff:x/y;
      6:begin
        if(y==0) return x;
        if(x==32'h80000000 && y==32'hffffffff) return 0;
        return 32'(sx%sy);
      end
      7:return y==0 ? x:x%y;
    endcase
  endfunction
  task automatic run_case(input [2:0] operation, input [31:0] x,y,
                          input logic cancel);
    integer elapsed;
    logic [31:0] wanted;
    wanted=expected(operation,x,y);
    @(negedge clk); req_valid=1; op=operation; a=x; b=y; owner=owner+1'b1;
    rsp_ready=0; kill_valid=0;
    #1;
    if(!req_ready) $fatal(1,"M idle not ready");
    @(posedge clk); #1;
    @(negedge clk); req_valid=0;
    if(cancel) begin kill_valid=1; kill_owner=owner; end
    // A one-register MUL can already be holding here. Settle the combinational
    // kill mask before observing rsp_valid, then wait for the discard edge.
    #1;
    if(cancel && rsp_valid) $fatal(1,"M kill did not immediately mask held result");
    elapsed=0;
    while(!rsp_valid && busy && elapsed<40) begin
      @(posedge clk); #1; elapsed++;
      if(req_ready) $fatal(1,"M capacity overwritten while busy");
      if(cancel && rsp_valid) $fatal(1,"M cancelled response visible");
    end
    if(cancel) begin
      if(busy || rsp_valid) $fatal(1,"M cancelled transaction failed to drain");
      @(negedge clk); kill_valid=0;
      checks++;
    end else begin
      if(!rsp_valid || result!==wanted || rsp_owner!==owner)
        $fatal(1,"M result op=%d a=%h b=%h got=%h owner=%d expected=%h",operation,x,y,result,rsp_owner,wanted);
      repeat(3) begin
        @(posedge clk); #1;
        if(!rsp_valid || result!==wanted || rsp_owner!==owner || req_ready)
          $fatal(1,"M holding/identity");
        checks++;held_checks++;
      end
      @(negedge clk); rsp_ready=1;
      @(posedge clk); #1;
      if(busy || rsp_valid) $fatal(1,"M response consumed twice");
      @(negedge clk); rsp_ready=0;
      checks++;
    end
  endtask
  logic [31:0] edge_values[6];
  task automatic kill_held_result(input [2:0] operation);
    integer elapsed;
    @(negedge clk);req_valid=1;op=operation;owner=owner+1'b1;
    a=32'h80000001;b=17;rsp_ready=0;kill_valid=0;
    @(posedge clk);#1;@(negedge clk);req_valid=0;
    elapsed=0;
    while(!rsp_valid && elapsed<40) begin @(posedge clk);#1;elapsed++;end
    if(!rsp_valid) $fatal(1,"M result timeout before kill");
    @(negedge clk);kill_valid=1;kill_owner=owner+1'b1;
    @(posedge clk);#1;
    if(!rsp_valid||!busy) $fatal(1,"wrong-owner kill cancelled result");checks++;wrong_owner_checks++;
    @(negedge clk);kill_owner=owner;rsp_ready=1;#1;
    if(rsp_valid) $fatal(1,"matching kill must mask same-edge consumption");checks++;same_edge_kills++;
    @(posedge clk);#1;
    if(busy||rsp_valid) $fatal(1,"held kill failed to free capacity");checks++;
    @(negedge clk);kill_valid=0;rsp_ready=0;
  endtask
  initial begin
    edge_values[0]=0; edge_values[1]=1; edge_values[2]=32'hffffffff;
    edge_values[3]=32'h80000000; edge_values[4]=32'h7fffffff; edge_values[5]=32'h87654321;
    repeat(2) @(negedge clk); rst=0;
    for(int operation=0;operation<8;operation++) begin
      for(int x=0;x<6;x++) for(int y=0;y<6;y++) run_case(3'(operation),edge_values[x],edge_values[y],0);
      for(int n=0;n<100;n++) run_case(3'(operation),$random(seed),$random(seed),0);
      run_case(3'(operation),32'h81234567,32'h1234,1);
      kill_held_result(3'(operation));
    end
    if(held_checks==0 || wrong_owner_checks!=8 || same_edge_kills!=8) $fatal(1,"M conflict coverage missing");
    $display("V2_M_CONFLICT held=%0d wrong_owner=%0d kill_consume=%0d",held_checks,wrong_owner_checks,same_edge_kills);
    $display("V2_PASS checks=%0d",checks); $finish;
  end
  initial begin #2000000; $fatal(1,"timeout"); end
endmodule
module tb_muldiv_conservative;
  tb_muldiv #(.FastMultiply(0)) u_test();
endmodule
