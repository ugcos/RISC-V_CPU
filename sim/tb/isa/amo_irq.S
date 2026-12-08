// A extension with an external interrupt (run_cpu.py --atomic --irq --traps 1, RTL only:
// the ISS runner cannot replay IRQs). The TB raises MEI when the store to 0x80001fe0 is
// accepted, right before two AMOs and an LR/SC loop. Wherever the interrupt lands, every
// AMO must take effect exactly once and the LR/SC loop must still converge; the TB checks
// that the IRQ boundary is precise.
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
  li t6,0x8000000b
  bne t5,t6,fail
  csrr t5,mtval
  bnez t5,fail
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s0,0x80001800
  sw zero,0(s0)
  sw zero,4(s0)
  li t0,0x800
  csrw mie,t0
  csrsi mstatus,8
  li t0,0x80001fe0
  li t1,1
  li t2,5
  sw t1,0(t0)
  amoadd.w a0,t2,(s0)
  amoadd.w a1,t2,(s0)
  addi s1,s0,4
  li t3,8
loop:
  lr.w a2,(s1)
  addi a2,a2,1
  sc.w a3,a2,(s1)
  bnez a3,loop
  addi t3,t3,-1
  bnez t3,loop
wait_irq:
  beqz s7,wait_irq
  CHECK(s7,1)
  CHECK(a0,0)
  CHECK(a1,5)
  lw a4,0(s0); CHECK(a4,10)
  lw a4,0(s1); CHECK(a4,8)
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
