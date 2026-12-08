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
  csrr t0,mcause
  bnez t0,fail
  csrr t0,mepc
  la t1,misaligned_branch
  bne t0,t1,fail
  csrr t2,mtval
  addi t1,t1,2
  bne t1,t2,fail
  addi t0,t0,8
  csrw mepc,t0
  addi s3,s3,1
  mret
.org 0x200
main:
  li s0,0
  li s1,0
  li s2,0
  li s3,0
  .rept 12
  .balign 8
  bne zero,zero,fail
  addi s0,s0,1
  .balign 8
  beq zero,zero,1f
  addi s1,s1,1
1:
  .endr
  li t0,12
  bne s0,t0,fail
  bnez s1,fail
  .balign 8
misaligned_branch:
  beq zero,zero,misaligned_branch+2
  addi s2,s2,1
  bnez s2,fail
  li t0,1
  bne s3,t0,fail
  # L0 link register dependencies and WAW remain illegal within one group.
  li t0,9
  .balign 8
  bne t0,t0,fail
  addi t0,t0,1
  li t1,10
  bne t0,t1,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
2:j 2b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
3:j 3b
