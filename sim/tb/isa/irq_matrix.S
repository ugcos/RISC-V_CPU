/* Pending while masked, CSR-enable boundary, priority and immediate MRET IRQ. */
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
  csrr t5,mepc
  bne t5,s8,fail
  csrr t5,mtval
  bnez t5,fail
  csrr t5,mcause
  li t6,0x8000000b
  beqz s7,check_irq
  li t6,1
  beq s7,t6,software_irq
  li t6,2
  bne s7,t6,fail
  li t6,0x80000007
  j check_irq
software_irq:
  li t6,0x80000003
check_irq:
  bne t5,t6,fail
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  la s8,resume_point
  li s0,0x80001fe0
  li t0,0x888
  csrw mie,t0
  li t1,1
  sw t1,0(s0)
  # All pending but global MIE is clear: forward progress is mandatory.
  csrr t2,mip
  bne t2,t0,fail
  bnez s7,fail
  csrw mie,zero
  csrsi mstatus,8
  # Global MIE set but every individual enable clear: still no trap/stall.
  addi s1,zero,7
  addi s2,zero,11
  add s3,s1,s2
  li t1,18
  bne s3,t1,fail
  bnez s7,fail
  csrw mie,t0
resume_point:
  # Every IRQ must preempt at this same actual architectural next-PC.
  li t0,3
  bne s7,t0,fail
  csrr t0,mip
  bnez t0,fail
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
