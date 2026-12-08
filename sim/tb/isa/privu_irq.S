// U-mode interrupt enable (run_cpu.py --atomic --privu --irq --traps 2, RTL only). The TB
// raises MEI when the store to 0x80001fe0 is accepted.
//  1. In U with mstatus.MIE=0 an M interrupt is still taken (lower privilege => enabled);
//     the trap records MPP=U and returns to U.
//  2. Back in M with MIE=0 the interrupt must stay pending until MIE is set.
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
#define CHECK(reg,val) li t6,val; bne reg,t6,fail
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
trap_entry:
  csrr t5,mcause
  li t4,8
  beq t5,t4,to_m           // ECALL from U: return to M
  li t4,0x8000000b
  bne t5,t4,fail
  csrr t5,mstatus
  li t4,0x1800
  and t5,t5,t4
  mv s6,t5                 // MPP seen by the interrupt
  addi s7,s7,1
  mret
to_m:
  li t4,0x1800
  csrs mstatus,t4
  csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  mret
.org 0x200
main:
  li s7,0
  li s6,-1
  li t0,0x800
  csrw mie,t0              // MEIE
  csrci mstatus,8          // MIE=0
  li t0,0x1800
  csrc mstatus,t0          // MPP=U
  la t0,user
  csrw mepc,t0
  mret
user:
  li t0,0x80001fe0
  li t1,1
  sw t1,0(t0)              // MEI raised while in U with MIE=0
wait_u:
  beqz s7,wait_u
  CHECK(s6,0)              // taken from U
  ecall                    // back to M (s7 unchanged)
  // 2. M with MIE=0: raise again, it must not be taken
  li t0,0x80001fe0
  li t1,1
  sw t1,0(t0)
  li t2,200
spin:
  addi t2,t2,-1
  bnez t2,spin
  CHECK(s7,1)              // still pending, not taken
  csrsi mstatus,8          // MIE=1: now it is taken
wait_m:
  li t0,2
  bne s7,t0,wait_m
  CHECK(s6,0x1800)         // taken from M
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
