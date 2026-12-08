/* A real older load fault cancels a younger DIV, then a completing MUL.
 * The TB holds only the real Vendor response; it does not inject a Trap.
 */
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
  csrw mepc,s9
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s0,77
  li s1,88
  li a0,12345
  li a1,7
  li t0,0x80003000
  la s8,load1
  la s9,resume1
  .balign 8
load1:
  lw t2,0(t0)
  addi t3,zero,9
  div s0,a0,a1
  addi s1,zero,99
resume1:
  li t5,77
  bne s0,t5,fail
  li t5,88
  bne s1,t5,fail
  la s8,load2
  la s9,resume2
  .balign 8
load2:
  lw t2,0(t0)
  addi t3,zero,10
  mul s0,a0,a1
  addi s1,zero,100
resume2:
  li t5,77
  bne s0,t5,fail
  li t5,88
  bne s1,t5,fail
  li t5,2
  bne s7,t5,fail
  li t4,24
reuse_loop:
  mul t2,a0,a1
  addi t3,zero,11
  li t5,86415
  bne t2,t5,fail
  addi t4,t4,-1
  bnez t4,reuse_loop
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
