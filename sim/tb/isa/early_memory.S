.option norvc
.section .text.init
.globl _start
.globl tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
trap_entry:
  csrr t5, mcause
  li t6, 11
  bne t5,t6,fail
  csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li sp,0x80001fc0
  li s7,0
  li t0,7
  li t1,11
  add t2,t0,t1
  li t3,18
  bne t2,t3,fail
  li t0,99
  li t0,17
  add t2,t0,t1
  li t3,28
  bne t2,t3,fail
  mul t2,t0,t1
  li s0,0
  li t3,187
  bne t2,t3,fail
  div t4,t2,t0
  bne t4,t1,fail
  rem t4,t2,t0
  bnez t4,fail
  li s0,0x80001800
  # First memory instruction after a resolved jump: no older MEM group.
  j store_target
  addi zero,zero,0
store_target:
  sw t2,0(s0)
  j load_target
  addi zero,zero,0
load_target:
  lw t4,0(s0)
  bne t4,t2,fail
  li t1,0x80
  sb t1,1(s0)
  lb t4,1(s0)
  li t3,-128
  bne t4,t3,fail
  lbu t4,1(s0)
  bne t4,t1,fail
  csrw mscratch,t2
  csrr t4,mscratch
  bne t4,t2,fail
  ecall
  li t0,1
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
