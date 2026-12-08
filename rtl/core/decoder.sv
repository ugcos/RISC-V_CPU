// Fixed RV32IMZicsr_Zifencei decode, plus A (LR/SC/AMO.W) when AtomicA=1, plus SRET and SFENCE.VMA when PrivS=1.
// CSR address legality is retirement's job.
module decoder #(parameter bit AtomicA = 0, parameter bit PrivS = 0) (
  input logic [31:0] instruction_i,
  output cpu_types_pkg::decoded_t decoded_o
);
  import cpu_types_pkg::*;
  logic [6:0] opcode, funct7;
  logic [2:0] funct3;
  assign opcode=instruction_i[6:0];
  assign funct7=instruction_i[31:25];
  assign funct3=instruction_i[14:12];
  always_comb begin
    decoded_o='0;
    decoded_o.rs1=instruction_i[19:15];
    decoded_o.rs2=instruction_i[24:20];
    decoded_o.rd=instruction_i[11:7];
    decoded_o.function3=funct3;
    decoded_o.csr_addr=instruction_i[31:20];
    decoded_o.kind=KindAlu;
    // Frozen ISA's all-zero minimum-length exception, not a C decode.
    decoded_o.illegal_tval=instruction_i;
    if(instruction_i[1:0]!=2'b11 && instruction_i[15:0]!=16'b0)
      decoded_o.illegal_tval={16'b0,instruction_i[15:0]};
    case(opcode)
      7'h37,7'h17: begin // LUI, AUIPC
        decoded_o.immediate={instruction_i[31:12],12'b0};
        decoded_o.write_rd=1'b1;
        decoded_o.b_imm=1'b1;
        decoded_o.a_pc=(opcode==7'h17);
        decoded_o.alu_op=opcode==7'h37 ? 4'd10:4'd0;
      end
      7'h33: begin
        decoded_o.use_rs1=1'b1; decoded_o.use_rs2=1'b1; decoded_o.write_rd=1'b1;
        if(funct7==7'h01) decoded_o.kind=KindM;
        else begin
          decoded_o.illegal=!(funct7==0 || (funct7==7'h20 && (funct3==0 || funct3==5)));
          case(funct3)
            3'd0: decoded_o.alu_op=funct7==7'h20 ? 4'd1:4'd0;
            3'd1: decoded_o.alu_op=4'd2;
            3'd2: decoded_o.alu_op=4'd3;
            3'd3: decoded_o.alu_op=4'd4;
            3'd4: decoded_o.alu_op=4'd5;
            3'd5: decoded_o.alu_op=funct7==7'h20 ? 4'd7:4'd6;
            3'd6: decoded_o.alu_op=4'd8;
            3'd7: decoded_o.alu_op=4'd9;
          endcase
        end
      end
      7'h13: begin
        decoded_o.use_rs1=1'b1; decoded_o.write_rd=1'b1; decoded_o.b_imm=1'b1;
        decoded_o.immediate={{20{instruction_i[31]}},instruction_i[31:20]};
        case(funct3)
          3'd0: decoded_o.alu_op=4'd0;
          3'd1: begin decoded_o.alu_op=4'd2; decoded_o.illegal=funct7!=0; end
          3'd2: decoded_o.alu_op=4'd3;
          3'd3: decoded_o.alu_op=4'd4;
          3'd4: decoded_o.alu_op=4'd5;
          3'd5: begin
            decoded_o.alu_op=funct7==7'h20 ? 4'd7:4'd6;
            decoded_o.illegal=funct7!=0 && funct7!=7'h20;
          end
          3'd6: decoded_o.alu_op=4'd8;
          3'd7: decoded_o.alu_op=4'd9;
        endcase
      end
      7'h63: begin
        decoded_o.kind=KindBranch; decoded_o.use_rs1=1'b1; decoded_o.use_rs2=1'b1;
        decoded_o.immediate={{19{instruction_i[31]}},instruction_i[31],instruction_i[7],
          instruction_i[30:25],instruction_i[11:8],1'b0};
        decoded_o.illegal=funct3==2 || funct3==3;
      end
      7'h6f: begin
        decoded_o.kind=KindJal; decoded_o.write_rd=1'b1;
        decoded_o.immediate={{11{instruction_i[31]}},instruction_i[31],instruction_i[19:12],
          instruction_i[20],instruction_i[30:21],1'b0};
      end
      7'h67: begin
        decoded_o.kind=KindJalr; decoded_o.write_rd=1'b1; decoded_o.use_rs1=1'b1;
        decoded_o.immediate={{20{instruction_i[31]}},instruction_i[31:20]};
        decoded_o.illegal=funct3!=0;
      end
      7'h03: begin
        decoded_o.kind=KindLoad; decoded_o.use_rs1=1'b1; decoded_o.write_rd=1'b1;
        decoded_o.immediate={{20{instruction_i[31]}},instruction_i[31:20]};
        decoded_o.illegal=!(funct3==0||funct3==1||funct3==2||funct3==4||funct3==5);
      end
      7'h23: begin
        decoded_o.kind=KindStore; decoded_o.use_rs1=1'b1; decoded_o.use_rs2=1'b1;
        decoded_o.immediate={{20{instruction_i[31]}},instruction_i[31:25],instruction_i[11:7]};
        decoded_o.illegal=funct3>2;
      end
      7'h2f: begin
        // A extension, word only. aq/rl need no decode: every AMO is serialized (see cpu.sv).
        decoded_o.illegal=!AtomicA || funct3!=3'd2;
        if(!decoded_o.illegal) begin
          decoded_o.kind=KindAmo; decoded_o.use_rs1=1'b1; decoded_o.write_rd=1'b1;
          decoded_o.use_rs2=funct7[6:2]!=5'b00010;
          case(funct7[6:2])
            5'b00010: decoded_o.illegal=instruction_i[24:20]!=0; // LR.W requires rs2=x0
            5'b00011,5'b00001,5'b00000,5'b00100,5'b01100,5'b01000,
            5'b10000,5'b10100,5'b11000,5'b11100: begin end
            default: decoded_o.illegal=1'b1;
          endcase
        end
      end
      7'h0f: begin
        decoded_o.kind=KindSystem;
        decoded_o.system_op = funct3 == 0 ? SysFence : SysFenceI;
        decoded_o.illegal=funct3!=0 && funct3!=1;
      end
      7'h73: begin
        if(funct3!=0 && funct3!=4) begin
          decoded_o.kind=KindCsr; decoded_o.write_rd=1'b1;
          decoded_o.use_rs1=!funct3[2];
          decoded_o.immediate={27'b0,instruction_i[19:15]};
        end else begin
          decoded_o.kind=KindSystem;
          case(instruction_i)
            32'h00000073: decoded_o.system_op = SysEcall;
            32'h00100073: decoded_o.system_op = SysEbreak;
            32'h30200073: decoded_o.system_op = SysMret;
            32'h10500073: decoded_o.system_op = SysWfi;
            32'h10200073: if(PrivS) decoded_o.system_op = SysSret; else decoded_o.illegal=1'b1;
            default: begin
              // SFENCE.VMA rs1,rs2: funct7 0001001, funct3 0, rd 0. Operands are not needed: the whole TLB is flushed.
              if(PrivS && funct7==7'b0001001 && instruction_i[14:7]==8'b0) decoded_o.system_op = SysSfence;
              else decoded_o.illegal=1'b1;
            end
          endcase
        end
      end
      default: decoded_o.illegal=1'b1;
    endcase
    if(decoded_o.illegal) begin
      decoded_o.use_rs1=1'b0; decoded_o.use_rs2=1'b0; decoded_o.write_rd=1'b0;
    end
  end
endmodule
