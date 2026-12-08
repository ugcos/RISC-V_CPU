# T080 BTB alias test. fa/fb/fc sit exactly 1 KiB / 2 KiB apart: their blocks share a BTB set and slot, and with
# a short partial tag (simulation BtbTagBits=2 -> pc[9:8]) they share one entry. fa's branch is always taken,
# fb's identical-offset branch is never taken (so fb sees fa's target: wrong direction + wrong target), fc's
# offset holds a JALR/return-like indirect jump. Each iteration also takes an ECALL whose trap entry (0x100)
# aliases code at 0x500. With full or 12-bit tags none of these alias. Architectural results must be identical.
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
  csrr t5,mcause
  li t6,11
  bne t5,t6,fail
  csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li sp,0x80001fc0
  li s0,0
  li s1,48
  li s2,0
  li s3,0
  li s4,0
  li s7,0
1:
  call fa
  call fb
  call fc
  call fd
  ecall
  addi s0,s0,1
  bne s0,s1,1b
  bne s2,s1,fail
  bne s3,s1,fail
  bne s4,s1,fail
  bne s7,s1,fail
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
# Code aliasing the trap entry block (0x100 + 1 KiB).
.org 0x500
fd:
  addi t0,zero,1
  addi t1,zero,2
  ret
.org 0x600
fa:
  addi t0,zero,1
  beq zero,zero,4f
  addi s2,s2,100
4:
  addi s2,s2,1
  ret
.org 0xa00
fb:
  addi t0,zero,1
  bne zero,zero,5f
  addi s3,s3,1
5:
  ret
.org 0xe00
fc:
  addi t0,zero,1
  la t1,6f
  jr t1
  addi s4,s4,100
6:
  addi s4,s4,1
  ret
