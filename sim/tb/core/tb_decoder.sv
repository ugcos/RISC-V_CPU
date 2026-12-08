`timescale 1ns/1ps
module tb_decoder;
  import cpu_types_pkg::*;
  logic [31:0] insn;
  decoded_t d;
  integer checks=0;
  decoder u_dut(.instruction_i(insn),.decoded_o(d));
  task automatic check_legal(input [31:0] bits, input logic good);
    insn=bits; #1;
    if(d.illegal !== !good) $fatal(1,"decode legality insn=%h illegal=%b expected=%b",bits,d.illegal,!good);
    if(!good && (d.write_rd || d.use_rs1 || d.use_rs2))
      $fatal(1,"illegal decode authorized operand/effect");
    checks++;
  endtask
  task automatic check_mtval(input [31:0] bits, expected);
    check_legal(bits,0);
    if(d.illegal_tval!==expected) $fatal(1,"decode mtval insn=%h got=%h expected=%h",bits,d.illegal_tval,expected);
    checks++;
  endtask
  initial begin
    check_legal(32'h003100b3,1); // add x1,x2,x3
    if(d.kind!=KindAlu || d.alu_op!=0 || !d.use_rs1 || !d.use_rs2 || !d.write_rd || d.rd!=1)
      $fatal(1,"ADD decode fields");
    check_legal(32'hfff10093,1); // addi x1,x2,-1
    if(d.immediate!==32'hffffffff || !d.b_imm || d.use_rs2) $fatal(1,"I immediate");
    check_legal(32'h800000b7,1);
    if(d.immediate!==32'h80000000 || d.alu_op!=10 || d.use_rs1) $fatal(1,"LUI fields");
    check_legal(32'h80000097,1);
    if(!d.a_pc || d.alu_op!=0) $fatal(1,"AUIPC fields");
    // R table exhaustive funct7/funct3: base, SUB/SRA and M only.
    for(int f7=0;f7<128;f7++) for(int f3=0;f3<8;f3++) begin
      check_legal((32'(f7)<<25)|(3<<20)|(2<<15)|(32'(f3)<<12)|(1<<7)|32'h33,
        f7==0 || f7==1 || (f7==32 && (f3==0 || f3==5)));
      if(f7==1 && (d.kind!=KindM || d.function3!=3'(f3))) $fatal(1,"M table");
    end
    // I shift upper bits: no unimplemented alternate shift encodings.
    for(int upper=0;upper<128;upper++) begin
      check_legal((32'(upper)<<25)|(7<<20)|(2<<15)|(1<<12)|(1<<7)|32'h13,upper==0);
      check_legal((32'(upper)<<25)|(7<<20)|(2<<15)|(5<<12)|(1<<7)|32'h13,upper==0 || upper==32);
    end
    for(int f3=0;f3<8;f3++) begin
      check_legal((32'(f3)<<12)|32'h00010083,f3==0||f3==1||f3==2||f3==4||f3==5);
      check_legal((32'(f3)<<12)|32'h00110023,f3<=2);
      check_legal((32'(f3)<<12)|32'h00208063,f3==0||f3==1||f3>=4);
      check_legal((32'(f3)<<12)|32'h000100e7,f3==0);
      check_legal((32'(f3)<<12)|32'h300100f3,f3!=0&&f3!=4);
    end
    check_legal(32'hfe208ee3,1); // beq x1,x2,-4
    if(d.immediate!==32'hfffffffc) $fatal(1,"B immediate");
    check_legal(32'hffdff0ef,1); // jal x1,-4
    if(d.immediate!==32'hfffffffc) $fatal(1,"J immediate");
    check_legal(32'hfe112e23,1); // sw x1,-4(x2)
    if(d.immediate!==32'hfffffffc || !d.use_rs2 || d.write_rd) $fatal(1,"S immediate");
    // Freeze literal system-op encodings independently of package constants.
    check_legal(32'h00000073,1); if(d.system_op!==3'd0) $fatal(1,"ECALL control encoding");
    check_legal(32'h00100073,1); if(d.system_op!==3'd1) $fatal(1,"EBREAK control encoding");
    check_legal(32'h30200073,1); if(d.system_op!==3'd2) $fatal(1,"MRET control encoding");
    check_legal(32'h0000000f,1); if(d.system_op!==3'd3) $fatal(1,"FENCE control encoding");
    check_legal(32'h0000100f,1); if(d.system_op!==3'd4) $fatal(1,"FENCE.I control encoding");
    check_legal(32'h10500073,1); if(d.system_op!==3'd5) $fatal(1,"WFI control encoding");
    check_legal(32'h30200073,1); check_legal(32'h10500073,1);
    check_legal(32'h10200073,0); check_legal(32'h00200073,0);
    check_legal(32'h0000000f,1); check_legal(32'h0000100f,1);
    check_legal(32'hfffF9f8f,1); // FENCE.I reserved imm/rs1/rd ignored
    check_mtval(32'h00000000,32'h00000000);
    check_mtval(32'habcd0000,32'habcd0000);
    check_mtval(32'habcd0001,32'h00000001);
    check_mtval(32'h12340002,32'h00000002);
    check_mtval(32'h99990004,32'h00000004);
    check_mtval(32'h02001013,32'h02001013);
    check_mtval(32'hffffffff,32'hffffffff);
    for(int n=0;n<65536;n++) if((n%4)!=3)
      check_mtval(32'habcd0000|32'(n),n==0 ? 32'habcd0000:32'(n));
    $display("V2_PASS checks=%0d",checks); $finish;
  end
endmodule
