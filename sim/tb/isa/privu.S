// U-mode directed test (run_cpu.py --atomic --privu --iss): mstatus/misa/mcounteren state as
// seen by Spike --priv=mu, MRET into U, U-mode ALU/load/store/AMO, every U-mode trap source
// (ECALL cause 8, EBREAK, illegal CSR access, gated counter, MRET, WFI with TW=1, misaligned
// load), MPP recorded on each trap, return to U after a trap, and the way back to M.
// Counter values are never compared (RTL and Spike cycle counts differ): counters are read with
// rd=x0 so only the access legality is observed.
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
#define CHECK(reg,val) li t6,val; bne reg,t6,fail
// Expect a trap: cause, tval, epc label, MPP after the trap (0 = U, 0x1800 = M).
#define TRAP(cause,tval,label,mpp) li s10,cause; li s11,tval; la s9,label; li s8,mpp
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
trap_entry:
  csrr t5,mcause
  li t4,8
  bne t5,t4,1f
  li t4,0x7777            // ECALL with a7=0x7777: leave U, continue in M at epc+4
  bne a7,t4,1f
  li t4,0x1800
  csrs mstatus,t4
  j 3f
1:bne t5,s10,fail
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
.org 0x200
main:
  li s7,0
  li s0,0x80001800
  // ---- reset state as architectural observations (compared against Spike)
  csrr a0,mstatus
  csrr a1,misa
  csrr a2,mcounteren
  li t0,-1
  csrw mcounteren,t0
  csrr a3,mcounteren
  csrw mcounteren,zero
  // WARL MPP: write 01 and 10, read back what is kept
  li t0,0x0800
  csrw mstatus,t0
  csrr a4,mstatus
  li t0,0x1000
  csrw mstatus,t0
  csrr a5,mstatus
  li t0,0x1800
  csrw mstatus,t0
  csrr a6,mstatus
  // MPRV is stored (no effect without PMP/MMU) and cleared by an MRET to U
  li t0,0x20000
  csrs mstatus,t0
  csrr a7,mstatus
  // ---- enter U: MPP=U, mepc=user
  li t0,0x1800
  csrc mstatus,t0
  la t0,user
  csrw mepc,t0
  mret
user:
  // ordinary U-mode work: ALU, load/store, AMO, LR/SC
  li t0,0x1234
  sw t0,0(s0)
  lw t1,0(s0)
  CHECK(t1,0x1234)
  li t2,1
  amoadd.w t3,t2,(s0)
  CHECK(t3,0x1234)
  lr.w t3,(s0)
  sc.w t4,t2,(s0)
  CHECK(t4,0)
  // ECALL from U: cause 8, MPP=U
  li a7,0
  TRAP(8,0,u_ecall,0)
u_ecall: ecall
  // (EBREAK is not compared: the core writes mtval=0, Spike writes the breakpoint address;
  //  both are legal and this is the existing M-mode behaviour, unchanged by PrivU.)
  // M CSR from U: illegal (read and write)
  TRAP(2,0x30002ff3,u_rd_mstatus,0)
u_rd_mstatus: csrr t6,mstatus
  TRAP(2,0x34031073,u_wr_mscratch,0)
u_wr_mscratch: csrw mscratch,t1
  // counter with mcounteren=0: illegal
  TRAP(2,0xc0002073,u_cycle_gated,0)
u_cycle_gated: csrr x0,cycle
  // MRET from U: illegal
  TRAP(2,0x30200073,u_mret,0)
u_mret: mret
  // WFI from U with TW=0: completes as a NOP
  wfi
  // misaligned load from U: cause 4
  addi t0,s0,1
  TRAP(4,0x80001801,u_misaligned,0)
u_misaligned: lw t1,0(t0)
  // back to M through the dedicated ECALL
  li a7,0x7777
  ecall
  // ---- M again: open the counters, set TW, re-enter U
  li a7,0
  li t0,7
  csrw mcounteren,t0
  li t0,0x200000
  csrs mstatus,t0
  csrr a0,mstatus
  li t0,0x1800
  csrc mstatus,t0
  la t0,user2
  csrw mepc,t0
  mret
user2:
  csrr x0,cycle            // allowed now (value not compared)
  csrr x0,instret
  csrr x0,time
  TRAP(2,0xc0302073,u_hpm3,0)
u_hpm3: csrr x0,hpmcounter3  // bit 3 of mcounteren is 0
  TRAP(2,0x10500073,u_wfi_tw,0)
u_wfi_tw: wfi              // TW=1: illegal from U
  li a7,0x7777
  ecall
  // ---- M: clear TW, finish
  li t0,0x200000
  csrc mstatus,t0
  csrr a1,mstatus
  li t0,10                 // 6 U traps + 2 more in user2 + 2 ECALLs back to M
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
