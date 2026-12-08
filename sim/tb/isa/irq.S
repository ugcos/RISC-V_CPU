.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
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
  li t0,0x800
  csrw mie,t0
  csrsi mstatus,8
  li t0,0x80001fe0
  li t1,1
  sw t1,0(t0)
  // IRQ is asserted while oldest accepted store awaits its response.
  li s1,7
  li s2,11
  mul s3,s1,s2
  li s4,77
  bne s3,s4,fail
wait_irq:
  beqz s7,wait_irq
  li t1,1
  bne s7,t1,fail
  fence.i
  li t0,0x80001ff0
  sw t1,0(t0)
1:j 1b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
