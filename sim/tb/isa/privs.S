// S-mode directed test (run_cpu.py --atomic --privu --privs --iss --traps 17): reset values and WARL masks of
// the new CSRs (misa.S, MPP, medeleg, mideleg, mie, mip, sstatus, sie/sip views, scounteren, satp ASID/PPN with
// MODE Bare), MRET into S, delegated and non-delegated traps from S and U (target handler, cause, tval, epc,
// SPP/MPP), SRET into U, U-mode WFI/SRET/CSR/counter rules with S present, TSR and TVM (SRET, satp,
// SFENCE.VMA), legal SFENCE.VMA and WFI in S, and the way back to M. Compared commit by commit against
// Spike --priv=msu. Counter values are never compared: counters are read with rd=x0.
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
#define CHECK(reg,val) li t6,val; bne reg,t6,fail
// Expect a trap: handler (0 = M, 1 = S), cause, tval, epc label, previous privilege bits (MPP or SPP field).
#define TRAP(target,cause,tval,label,prev) li s5,target; li s10,cause; li s11,tval; la s9,label; li s8,prev
_start:
  la t0,m_trap
  csrw mtvec,t0
  j main
// ---------------- M handler: cause 9 or 8 with a7=0x7777 is a service call, everything else is checked
.org 0x100
m_trap:
  csrr t5,mcause
  li t4,0x7777
  bne a7,t4,1f
  // service: s3 = mstatus bits to clear, s4 = bits to set, s2 = new medeleg, return to epc+4
  csrc mstatus,s3
  csrs mstatus,s4
  csrw medeleg,s2
  li a7,0
  j 3f
1:bnez s5,fail            // expected the S handler
  bne t5,s10,fail
  csrr t5,mtval
  bne t5,s11,fail
  csrr t5,mepc
  bne t5,s9,fail
  csrr t5,mstatus
  li t4,0x1800
  and t5,t5,t4
  bne t5,s8,fail
3:csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
// ---------------- S handler
.org 0x180
s_trap:
  csrr t5,scause
  li t4,0x5555             // service from U: return to S at epc+4
  bne a7,t4,1f
  li t4,0x100
  csrs sstatus,t4
  li a7,0
  j 3f
1:beqz s5,fail             // expected the M handler
  bne t5,s10,fail
  csrr t5,stval
  bne t5,s11,fail
  csrr t5,sepc
  bne t5,s9,fail
  csrr t5,sstatus
  li t4,0x100
  and t5,t5,t4
  bne t5,s8,fail
3:csrr t5,sepc
  addi t5,t5,4
  csrw sepc,t5
  addi s7,s7,1
  sret
.org 0x280
main:
  li s7,0
  li s0,0x80001800
  li s3,0
  li s4,0
  li s5,0
  li s2,0x114
  // ---- reset state and WARL masks (values compared against Spike as GPR results)
  csrr a0,misa
  csrr a1,mstatus
  li t0,-1
  csrw medeleg,t0
  csrr a2,medeleg
  csrw mideleg,t0
  csrr a3,mideleg
  csrw mie,t0
  csrr a4,mie
  csrr a5,sie
  csrw mip,t0               // mip itself is not read back: Spike's CLINT drives MTIP
  csrr a6,sip
  csrw mip,zero
  csrw mie,zero
  csrw scounteren,t0
  csrr a7,scounteren
  csrw scounteren,zero
  // sstatus: only the defined S bits. Spike makes FS writable whenever S exists (SD follows); the core has no F
  // and keeps FS read-only 0, which the privileged spec allows, so FS/SD are not written here.
  li t0,0x000c0122
  csrw sstatus,t0
  csrr t1,sstatus
  csrr t2,mstatus
  csrw sstatus,zero
  li t0,0x7fffffff          // MODE Bare, every ASID and PPN bit
  csrw satp,t0
  csrr t1,satp
  csrw satp,zero
  // WARL MPP: 01 (S) is kept, 10 becomes U
  li t0,0x1800
  csrc mstatus,t0
  li t0,0x0800
  csrs mstatus,t0
  csrr t1,mstatus
  li t0,0x1800
  csrc mstatus,t0
  li t0,0x1000
  csrs mstatus,t0
  csrr t2,mstatus
  // ---- delegation: illegal instruction (2), misaligned load (4), U ECALL (8); S ECALL (9) stays in M
  li t0,0x114
  csrw medeleg,t0
  csrw mideleg,zero
  la t0,s_trap
  csrw stvec,t0
  li t0,7
  csrw mcounteren,t0        // S may read the counters; U also needs scounteren
  // ---- enter S
  li t0,0x1800
  csrc mstatus,t0
  li t0,0x0800
  csrs mstatus,t0
  la t0,super
  csrw mepc,t0
  li a7,0
  mret
super:
  csrw sscratch,s0
  csrr t1,sscratch
  CHECK(t1,0x80001800)
  csrr x0,cycle             // mcounteren.CY=1: allowed in S
  li t0,0x2468
  sw t0,4(s0)
  lw t1,4(s0)
  CHECK(t1,0x2468)
  // ECALL from S: cause 9, not delegated -> M, MPP=S
  TRAP(0,9,0,s_ecall,0x0800)
s_ecall: ecall
  // M CSR from S: illegal, delegated -> S, SPP=S
  TRAP(1,2,0x30002ff3,s_rd_mstatus,0x100)
s_rd_mstatus: csrr t6,mstatus
  // misaligned load from S: delegated -> S
  addi t0,s0,2
  TRAP(1,4,0x80001802,s_misaligned,0x100)
s_misaligned: lw t1,0(t0)
  // SRET into U
  li t0,0x100
  csrc sstatus,t0
  la t0,user
  csrw sepc,t0
  sret
user:
  li t0,0x1357
  sw t0,8(s0)
  lw t1,8(s0)
  CHECK(t1,0x1357)
  li t2,1
  addi t0,s0,8
  amoadd.w t3,t2,(t0)
  // ECALL from U: delegated -> S, SPP=U
  TRAP(1,8,0,u_ecall,0)
u_ecall: ecall
  TRAP(1,2,0x10002ff3,u_rd_sstatus,0)
u_rd_sstatus: csrr t6,sstatus
  TRAP(1,2,0x10200073,u_sret,0)
u_sret: sret
  TRAP(1,2,0x10500073,u_wfi,0)
u_wfi: wfi                  // with S present, WFI in U is illegal even with TW=0
  TRAP(1,2,0xc0002073,u_cycle,0)
u_cycle: csrr x0,cycle      // mcounteren.CY=1 but scounteren.CY=0
  TRAP(1,2,0x12000073,u_sfence,0)
u_sfence: sfence.vma
  // back to S through the S service call
  li a7,0x5555
  ecall
  // ---- S again: legal SFENCE.VMA, satp access, WFI with TW=0
  sfence.vma
  csrr t1,satp
  wfi
  // ask M to set TSR (bit 22) and TVM (bit 20) and to stop delegating illegal instructions: with TSR=1 the
  // S handler could not return with SRET, so these traps go to M (MPP=S)
  li s4,0x500000
  li s3,0
  li s2,0x110
  li a7,0x7777
  ecall
  TRAP(0,2,0x10200073,s_sret_tsr,0x0800)
s_sret_tsr: sret
  TRAP(0,2,0x18002ff3,s_satp_tvm,0x0800)
s_satp_tvm: csrr t6,satp
  TRAP(0,2,0x12000073,s_sfence_tvm,0x0800)
s_sfence_tvm: sfence.vma
  // ask M to clear TSR/TVM and set TW (bit 21): WFI in S becomes illegal
  li s4,0x200000
  li s3,0x500000
  li s2,0x114
  li a7,0x7777
  ecall
  TRAP(1,2,0x10500073,s_wfi_tw,0x100)
s_wfi_tw: wfi
  // back to M: S ECALL service with MPP forced to M on return
  li s4,0x1800
  li s3,0x200000
  li a7,0x7777
  ecall
  // ---- M: finish
  csrr a0,mstatus
  csrr a1,sstatus
  li t0,17                 // 13 checked traps + 1 U->S and 3 S->M service ECALLs
  bne s7,t0,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
1:j 1b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
