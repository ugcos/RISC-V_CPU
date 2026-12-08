/* Real old load fault held until a younger unresolved taken branch is in EX.
 * Handler checks literal fields and all wrong-path RF/memory effects. */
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
  li t6,5
  bne t5,t6,fail
  csrr t5,mtval
  li t6,0x80003000
  bne t5,t6,fail
  csrr t5,mepc
  bne t5,s8,fail
  la t5,resume
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s0,0x80001800
  li s1,19
  sw s1,0(s0)
  li s2,0x80003000
  li s3,77
  la s8,old_load
  .balign 8
old_load:
  lw t0,0(s2)
  addi t1,zero,1
  addi t2,zero,2
  addi t3,zero,3
  bne s1,zero,wrong_taken
  addi s3,zero,99
wrong_taken:
  sw zero,0(s0)
  addi s3,zero,100
resume:
  li t5,77
  bne s3,t5,fail
  lw t5,0(s0)
  bne t5,s1,fail
  li t5,1
  bne s7,t5,fail
  li t4,8
loop:
  addi t4,t4,-1
  bnez t4,loop
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
done: j done
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
  j fail
