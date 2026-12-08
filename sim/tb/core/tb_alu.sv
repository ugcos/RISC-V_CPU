`timescale 1ns/1ps
module tb_alu;
  logic [3:0] op;
  logic [31:0] a,b;
  wire [31:0] result;
  wire legal;
  integer checks=0;
  alu u_dut(.op_i(op), .a_i(a), .b_i(b), .result_o(result), .legal_o(legal));
  task automatic check(input [3:0] code, input [31:0] x,y,expected,
                       input logic valid);
    op=code; a=x; b=y; #1;
    if (result !== expected || legal !== valid)
      $fatal(1,"ALU op=%d a=%h b=%h got=%h/%b expected=%h/%b",
             code,x,y,result,legal,expected,valid);
    checks++;
  endtask
  function automatic [31:0] reference(input int code, input [31:0] x,y);
    // Deliberately separate public operation semantics from RTL case layout.
    case(code)
      0: return x+y;
      1: return x-y;
      2: return x << (y%32);
      3: return $signed(x)<$signed(y) ? 32'd1:32'd0;
      4: return x<y ? 32'd1:32'd0;
      5: return x^y;
      6: return x >> (y%32);
      7: return $signed(x) >>> (y%32);
      8: return x|y;
      9: return x&y;
      10:return y;
      default:return 0;
    endcase
  endfunction
  logic [31:0] x,y;
  integer seed=32'h1201;
  initial begin
    check(0,32'hffffffff,1,0,1);
    check(1,0,1,32'hffffffff,1);
    check(2,1,31,32'h80000000,1);
    check(2,1,32,1,1);
    check(3,32'h80000000,0,1,1);
    check(4,32'h80000000,0,0,1);
    check(7,32'h80000000,31,32'hffffffff,1);
    check(6,32'h80000000,31,1,1);
    for(int n=0;n<400;n++) begin
      x=$random(seed); y=$random(seed);
      for(int c=0;c<16;c++) check(4'(c),x,y,reference(c,x,y),c<=10);
    end
    $display("V2_PASS checks=%0d",checks); $finish;
  end
endmodule
