/* An accepted, zero-effect Store error wins IRQ; MRET then takes pending IRQ. */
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
  bnez s7,interrupt_handler
  csrr t5,mcause
  li t6,7
  bne t5,t6,fail
  csrr t5,mtval
  li t6,0x80003000
  bne t5,t6,fail
  csrr t5,mepc
  bne t5,s8,fail
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
interrupt_handler:
  li t6,1
  bne s7,t6,fail
  csrr t5,mcause
  li t6,0x8000000b
  bne t5,t6,fail
  csrr t5,mtval
  bnez t5,fail
  csrr t5,mepc
  addi t6,s8,4
  bne t5,t6,fail
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  la s8,faulting_store
  li t0,0x800
  csrw mie,t0
  csrsi mstatus,8
  li s0,0x80003000
  li t1,1
faulting_store:
  sw t1,0(s0)
  li t0,2
  bne s7,t0,fail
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
