/* Wrong-path Store/MUL must never escape a registered branch cancellation. */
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
trap_entry: j fail
.org 0x200
main:
  li s0,0x80001800
  li s1,0x12345678
  sw s1,0(s0)
  .balign 8
  j target0
  sw zero,0(s0)
target0:
  lw t0,0(s0)
  bne t0,s1,fail
  .balign 8
  j target1
  mul s1,zero,zero
target1:
  lw t0,0(s0)
  bne t0,s1,fail
  lw t1,0(s0)
  beq t1,s1,target2
  sw zero,0(s0)
target2:
  lw t0,0(s0)
  bne t0,s1,fail
  la t0,target3
  jalr zero,0(t0)
  sw zero,0(s0)
target3:
  lw t0,0(s0)
  bne t0,s1,fail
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
