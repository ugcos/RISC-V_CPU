/* IRQ eligibility changes at serialized CSR retirement, not at Issue. */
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
  csrr t5,mepc
  bne t5,s8,fail
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li t0,0x800
  csrw mie,t0
  la s8,after_enable1
  csrsi mstatus,8
  # TB raises MEIP before the above CSR's retirement edge; it must retire first.
after_enable1:
  li t5,1
  bne s7,t5,fail
  la s8,after_enable2
  csrci mstatus,8
  # A second MEIP arrives at the CLEAR retirement edge and must remain masked.
  li s3,17
  csrr t5,mstatus
  andi t5,t5,8
  bnez t5,fail
  csrr t5,mip
  li t6,0x800
  and t5,t5,t6
  bne t5,t6,fail
  li t5,1
  bne s7,t5,fail
  csrsi mstatus,8
after_enable2:
  li t5,2
  bne s7,t5,fail
  li t5,17
  bne s3,t5,fail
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
