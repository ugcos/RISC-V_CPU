// PrivU (Linux): M and U privilege. priv_m_q is the current privilege; mstatus.MPP (M or U),
// MPRV (stored, no effect: there is no PMP/MMU) and TW become writable; mcounteren gates U
// access to the counter CSRs; U-mode cannot touch non-user CSRs; M interrupts are always
// enabled while in U. PrivU=0 keeps the original M-only file bit for bit.
// PrivS (Linux MMU, docs/linux/MMU_DESIGN.md section 2; requires PrivU): M, S and U. priv_q holds the
// 2-bit privilege; MPP is 2 bits (WARL: 10 becomes U); sstatus (SIE/SPIE/SPP/SUM/MXR), TVM/TSR,
// medeleg/mideleg, S-level interrupts (SSIP/STIP/SEIP software-writable in mip), sie/sip views,
// stvec/sscratch/sepc/scause/stval, scounteren and satp. Traps go to S when delegated and taken
// at S or U; SRET returns through sepc. The write masks follow Spike (riscv/csrs.cc) so that
// directed tests compare commit by commit. PrivS=0 keeps the PrivU file unchanged.
// MmuSv32: satp.MODE may be set to Sv32 (otherwise it stays Bare; ASID and PPN are always stored).
module csr_file #(parameter logic [31:0] TrapEntry=32'h100,parameter bit AtomicA=0,parameter bit PrivU=0,
                  parameter bit PrivS=0,parameter bit MmuSv32=0)(
 input wire clk_i,rst_i,valid_i,commit_i,source_nonzero_i,trap_i,mret_i,
 input wire sret_i,                       // PrivS only; ignored otherwise
 input wire [11:0] address_i,
 input wire [2:0] function_i,
 input wire [31:0] source_i,trap_pc_i,trap_cause_i,trap_tval_i,
 input wire [1:0] retire_count_i,
 input wire [63:0] time_i,
 input wire irq_software_i,irq_timer_i,irq_external_i,
 output logic [31:0] value_o,trap_vector_o,exception_pc_o,
 output wire illegal_o,irq_o,
 output wire [4:0] irq_cause_o,
 output wire priv_u_o,tw_o,
 // PrivS outputs (constant M-only/U values otherwise)
 output wire [1:0] priv_o,                // current privilege: 3 M, 1 S, 0 U
 output wire tsr_o,tvm_o,
 output wire [31:0] sret_pc_o,            // sepc
 output wire mprv_o,sum_o,mxr_o,
 output wire [1:0] mpp_o,
 output wire [31:0] satp_o,
 // PrivS: trap target state for the core to select the entry itself (no combinational path through this file
 // from the trap cause back to the core's redirect; Verilator cannot schedule that loop).
 output wire [31:0] mtvec_o,stvec_o,medeleg_o,mideleg_o
);
 localparam logic [1:0] PrvU=2'd0,PrvS=2'd1,PrvM=2'd3;
 // Spike masks (riscv/csrs.cc): medeleg 0-9, page faults 12/13/15, hardware error 19 (Zicntr); mideleg SSIP/STIP/SEIP.
 localparam logic [31:0] MedelegMask=32'h0008_b3ff,MidelegMask=32'h0000_0222; logic priv_m_q,mpp_m_q,mprv_q,tw_q;
 logic [31:0] counteren_q;
 // PrivS state
 logic [1:0] priv_q,mpp_q;
 logic sie_q,spie_q,spp_q,sum_q,mxr_q,tvm_q,tsr_q;
 logic [1:0] fs_q;
 logic [31:0] medeleg_q,mideleg_q,stvec_q,sscratch_q,sepc_q,scause_q,stval_q,scounteren_q,satp_q;
 logic [2:0] sip_sw_q; // {SEIP,STIP,SSIP} software-written pending bits
 wire [1:0] priv=PrivS ? priv_q:(PrivU && !priv_m_q ? PrvU:PrvM);
 wire in_u=PrivU && priv==PrvU;
 wire in_s=PrivS && priv==PrvS;
 wire user_counter=(address_i[11:5]==7'b1100000) || (address_i[11:5]==7'b1100100); // 0xC00-0xC1F, 0xC80-0xC9F
 assign priv_u_o=in_u;
 assign tw_o=PrivU && tw_q;
 assign priv_o=priv;
 assign tsr_o=PrivS && tsr_q;
 assign tvm_o=PrivS && tvm_q;
 assign sret_pc_o=PrivS ? sepc_q:32'b0;
 assign mprv_o=PrivS && mprv_q;
 assign sum_o=PrivS && sum_q;
 assign mxr_o=PrivS && mxr_q;
 assign mpp_o=PrivS ? mpp_q:PrvM;
 assign satp_o=PrivS ? satp_q:32'b0;
 logic mie_q,mpie_q;
 logic [31:0] enables_q,mtvec_q,scratch_q,epc_q,cause_q,tval_q;
 logic [2:0] inhibit_q;
 logic [63:0] cycle_q,instret_q;
 logic [31:0] pending,updated;
 logic exists,write_intent,write_fire,counter_denied,s_denied;
 assign pending={20'b0,irq_external_i,1'b0,PrivS && sip_sw_q[2],1'b0,irq_timer_i,1'b0,PrivS && sip_sw_q[1],1'b0,
   irq_software_i,1'b0,PrivS && sip_sw_q[0],1'b0};
 // Interrupt selection. PrivS: M-level set (not delegated) when priv<M or MIE; S-level set (delegated)
 // when priv<S or (priv==S and SIE); the M-level set wins; priority MEI MSI MTI SEI SSI STI.
 wire [31:0] armed=enables_q & pending;
 wire [31:0] m_set=(!PrivS || priv!=PrvM || mie_q) ? armed & ~mideleg_q:32'b0;
 wire [31:0] s_set=(priv==PrvU || (priv==PrvS && sie_q)) ? armed & mideleg_q:32'b0;
 wire [31:0] take_set=|m_set ? m_set:s_set;
 function automatic [4:0] irq_priority(input [31:0] s);
   if(s[11]) return 5'd11; if(s[3]) return 5'd3; if(s[7]) return 5'd7;
   if(s[9]) return 5'd9; if(s[1]) return 5'd1; return 5'd5;
 endfunction
 assign irq_o=PrivS ? |take_set:(mie_q || in_u) && |(enables_q & pending);
 assign irq_cause_o=PrivS ? irq_priority(take_set):
   (enables_q[11] && pending[11]) ? 5'd11:
   (enables_q[3] && pending[3]) ? 5'd3:5'd7;
 // Trap target: S when delegated and the trap is taken at S or U.
 wire trap_to_s=PrivS && priv!=PrvM &&
   (trap_cause_i[31] ? mideleg_q[trap_cause_i[4:0]]:medeleg_q[trap_cause_i[4:0]]);
 // PrivS: mtvec/stvec MODE bit 0 (vectored) is kept as in Spike; an interrupt then enters at base + 4*cause.
 wire [31:0] tvec=trap_to_s ? stvec_q:mtvec_q;
 assign trap_vector_o=tvec;   // PrivS cores use mtvec_o/stvec_o and their own selection (cpu.sv trap_target)
 assign mtvec_o=mtvec_q; assign stvec_o=PrivS ? stvec_q:32'b0;
 assign medeleg_o=PrivS ? medeleg_q:32'b0; assign mideleg_o=PrivS ? mideleg_q:32'b0;
 assign exception_pc_o=epc_q;
 assign write_intent=function_i[1:0]==1 || source_nonzero_i;
 // Counter access below M: mcounteren, and at U also scounteren (PrivS).
 assign counter_denied=user_counter && priv!=PrvM &&
   (!counteren_q[address_i[4:0]] || (PrivS && priv==PrvU && !scounteren_q[address_i[4:0]]));
 // TVM: satp access at S traps.
 assign s_denied=PrivS && in_s && tvm_q && address_i==12'h180;
 assign illegal_o=valid_i && (!exists || function_i[1:0]==0 ||
   (write_intent && address_i[11:10]==2'b11) ||
   (PrivS ? (address_i[9:8]>priv || counter_denied || s_denied):
    (in_u && (address_i[9:8]!=2'b00 || (user_counter && !counteren_q[address_i[4:0]])))));
 assign write_fire=valid_i && commit_i && write_intent && !illegal_o;
 function automatic [31:0] legal_cause(input [31:0] c);
   if((!c[31] && (c<=7 || c==11 || (PrivU && c==8) || (PrivS && (c==9 || c==12 || c==13 || c==15)))) ||
      c==32'h80000003 || c==32'h80000007 || c==32'h8000000b ||
      (PrivS && (c==32'h80000001 || c==32'h80000005 || c==32'h80000009))) return c;
   return 0;
 endfunction
 // FS: writable with S present (the privileged spec allows it without F; Spike does it), SD = FS==Dirty.
 wire [31:0] status_s={fs_q==2'b11,11'b0,mxr_q,sum_q,3'b0,fs_q,4'b0,spp_q,2'b0,spie_q,3'b0,sie_q,1'b0};
 always_comb begin
   value_o=0;exists=1;
   case(address_i)
     12'h300:value_o=PrivS ? (32'(mpp_q)<<11 | 32'(mprv_q)<<17 | 32'(tvm_q)<<20 | 32'(tw_q)<<21 | 32'(tsr_q)<<22 |
                             status_s | (32'(mie_q)<<3) | (32'(mpie_q)<<7)):
       (PrivU ? (32'(mpp_m_q)*32'h1800 | 32'(mprv_q)<<17 | 32'(tw_q)<<21):32'h1800) |
       (32'(mie_q)<<3) | (32'(mpie_q)<<7);
     12'h301:value_o=32'h40001100 | 32'(AtomicA) | (32'(PrivU)<<20) | (32'(PrivS)<<18);
     12'h306:begin value_o=counteren_q;exists=PrivU; end
     12'h310:value_o=0;
     12'h304:value_o=enables_q;
     12'h344:value_o=pending;
     12'h305:value_o=mtvec_q;
     12'h320:value_o={29'b0,inhibit_q};
     12'h340:value_o=scratch_q;
     12'h341:value_o=epc_q;
     12'h342:value_o=cause_q;
     12'h343:value_o=tval_q;
     12'h302:begin value_o=medeleg_q;exists=PrivS; end
     12'h303:begin value_o=mideleg_q;exists=PrivS; end
     12'h100:begin value_o=status_s;exists=PrivS; end
     12'h104:begin value_o=enables_q & mideleg_q;exists=PrivS; end
     12'h144:begin value_o=pending & mideleg_q;exists=PrivS; end
     12'h105:begin value_o=stvec_q;exists=PrivS; end
     12'h106:begin value_o=scounteren_q;exists=PrivS; end
     12'h140:begin value_o=sscratch_q;exists=PrivS; end
     12'h141:begin value_o=sepc_q;exists=PrivS; end
     12'h142:begin value_o=scause_q;exists=PrivS; end
     12'h143:begin value_o=stval_q;exists=PrivS; end
     12'h180:begin value_o=satp_q;exists=PrivS; end
     12'hb00,12'hc00:value_o=cycle_q[31:0];
     12'hb80,12'hc80:value_o=cycle_q[63:32];
     12'hb02,12'hc02:value_o=instret_q[31:0];
     12'hb82,12'hc82:value_o=instret_q[63:32];
     12'hc01:value_o=time_i[31:0];
     12'hc81:value_o=time_i[63:32];
     12'hf11,12'hf12,12'hf13,12'hf14,12'hf15:value_o=0;
     default:begin
       exists=(address_i>=12'hb03&&address_i<=12'hb1f)||
         (address_i>=12'hb83&&address_i<=12'hb9f)||
         (address_i>=12'h323&&address_i<=12'h33f)||
         (address_i>=12'hc03&&address_i<=12'hc1f)||
         (address_i>=12'hc83&&address_i<=12'hc9f);
     end
   endcase
   case(function_i[1:0])
     1:updated=source_i;
     2:updated=value_o | source_i;
     3:updated=value_o & ~source_i;
     default:updated=value_o;
   endcase
 end
 // WARL MPP for PrivS: M and S keep their value, U and the reserved 10 become U.
 function automatic [1:0] legal_mpp(input [1:0] p);
   return p==PrvM ? PrvM:(p==PrvS ? PrvS:PrvU);
 endfunction
 always_ff @(posedge clk_i) begin
   if(rst_i) begin
     mie_q<=0;mpie_q<=0;enables_q<=0;mtvec_q<={TrapEntry[31:2],2'b0};
     scratch_q<=0;epc_q<=0;cause_q<=0;tval_q<=0;inhibit_q<=0;
     cycle_q<=0;instret_q<=0;
     priv_m_q<=1;mpp_m_q<=0;mprv_q<=0;tw_q<=0;counteren_q<=0;
     priv_q<=PrvM;mpp_q<=PrvU;fs_q<=0;sie_q<=0;spie_q<=0;spp_q<=0;sum_q<=0;mxr_q<=0;tvm_q<=0;tsr_q<=0;
     medeleg_q<=0;mideleg_q<=0;stvec_q<=0;sscratch_q<=0;sepc_q<=0;scause_q<=0;stval_q<=0;
     scounteren_q<=0;satp_q<=0;sip_sw_q<=0;
   end else begin
     if(!inhibit_q[0]) cycle_q<=cycle_q+64'd1;
     if(!inhibit_q[2]) instret_q<=instret_q+64'(retire_count_i);
     if(write_fire) case(address_i)
       12'h300:begin
         mie_q<=updated[3];mpie_q<=updated[7];
         // WARL MPP: M (11) stays M, every other value (U, absent S, reserved) becomes U.
         if(PrivU && !PrivS) begin mpp_m_q<=updated[12:11]==2'b11;mprv_q<=updated[17];tw_q<=updated[21]; end
         if(PrivS) begin
           mpp_q<=legal_mpp(updated[12:11]);mprv_q<=updated[17];tw_q<=updated[21];
           tvm_q<=updated[20];tsr_q<=updated[22];
           sie_q<=updated[1];spie_q<=updated[5];spp_q<=updated[8];sum_q<=updated[18];mxr_q<=updated[19];fs_q<=updated[14:13];
         end
       end
       12'h306:if(PrivU) counteren_q<=updated & 32'h7; // WARL: CY/TM/IR only; hpm counters stay M-only
       12'h304:enables_q<=updated & (PrivS ? 32'haaa:32'h888);
       12'h344:if(PrivS) sip_sw_q<={updated[9],updated[5],updated[1]};
       12'h305:mtvec_q<={updated[31:2],1'b0,PrivS && updated[0]};
       12'h320:inhibit_q<=updated[2:0]&3'b101;
       12'h340:scratch_q<=updated;
       12'h341:epc_q<={updated[31:2],2'b0};
       12'h342:cause_q<=legal_cause(updated);
       12'h343:tval_q<=updated;
       12'h302:if(PrivS) medeleg_q<=updated & MedelegMask;
       12'h303:if(PrivS) mideleg_q<=updated & MidelegMask;
       12'h100:if(PrivS) begin
         sie_q<=updated[1];spie_q<=updated[5];spp_q<=updated[8];sum_q<=updated[18];mxr_q<=updated[19];fs_q<=updated[14:13];
       end
       12'h104:if(PrivS) enables_q<=(enables_q & ~mideleg_q) | (updated & mideleg_q);
       12'h144:if(PrivS && mideleg_q[1]) sip_sw_q[0]<=updated[1]; // only SSIP is writable through sip
       12'h105:if(PrivS) stvec_q<={updated[31:2],1'b0,updated[0]};
       12'h106:if(PrivS) scounteren_q<=updated & 32'h7;
       12'h140:if(PrivS) sscratch_q<=updated;
       12'h141:if(PrivS) sepc_q<={updated[31:2],2'b0};
       12'h142:if(PrivS) scause_q<=legal_cause(updated);
       12'h143:if(PrivS) stval_q<=updated;
       // satp: MODE only becomes Sv32 with MmuSv32; ASID (9 bits) and PPN are always stored (Spike).
       12'h180:if(PrivS) satp_q<={MmuSv32 ? updated[31]:satp_q[31],updated[30:0]};
       12'hb00:cycle_q<={cycle_q[63:32],updated};
       12'hb80:cycle_q<={updated,cycle_q[31:0]};
       12'hb02:instret_q<={instret_q[63:32],updated};
       12'hb82:instret_q<={updated,instret_q[31:0]};
       default:begin end // Fixed WARL/zero counters and hardware mip ignore writes.
     endcase
     if(mret_i) begin
       mie_q<=mpie_q;mpie_q<=1;
       if(PrivU && !PrivS) begin priv_m_q<=mpp_m_q;mpp_m_q<=0;if(!mpp_m_q) mprv_q<=0; end
       if(PrivS) begin priv_q<=mpp_q;mpp_q<=PrvU;if(mpp_q!=PrvM) mprv_q<=0; end
     end
     if(PrivS && sret_i) begin
       priv_q<=spp_q ? PrvS:PrvU;spp_q<=0;sie_q<=spie_q;spie_q<=1;mprv_q<=0;
     end
     if(trap_i) begin
       if(trap_to_s) begin
         spie_q<=sie_q;sie_q<=0;spp_q<=priv==PrvS;priv_q<=PrvS;
         sepc_q<={trap_pc_i[31:2],2'b0};scause_q<=trap_cause_i;stval_q<=trap_tval_i;
       end else begin
         mpie_q<=mie_q;mie_q<=0;epc_q<={trap_pc_i[31:2],2'b0};
         cause_q<=trap_cause_i;tval_q<=trap_tval_i;
         if(PrivU && !PrivS) begin mpp_m_q<=priv_m_q;priv_m_q<=1; end
         if(PrivS) begin mpp_q<=priv;priv_q<=PrvM; end
       end
     end
     // synthesis translate_off
     if(trap_i && (mret_i || write_fire || (PrivS && sret_i))) $fatal(1,"CSR/trap effects must be serialized");
     if(mret_i && PrivS && sret_i) $fatal(1,"MRET and SRET together");
     if(PrivS && !PrivU) $fatal(1,"PrivS requires PrivU");
     if(retire_count_i>2) $fatal(1,"invalid retirement count");
     if(commit_i && (!valid_i || illegal_o)) $fatal(1,"illegal CSR commit");
     // synthesis translate_on
   end
 end
endmodule
