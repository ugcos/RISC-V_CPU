/* Common frozen-ISA/Spike synchronous subset; no counter/IRQ masking. */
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
  bne t5,s10,fail
  csrr t5,mtval
  bne t5,s11,fail
  csrr t5,mepc
  bne t5,s9,fail
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s10,11
  li s11,0
  la s9,ecall_case
ecall_case: ecall
  li s10,2
  li s11,1
  la s9,illegal_short
illegal_short: .word 0xabcd0001
  li s11,0x02001013
  la s9,illegal_shift
illegal_shift: .word 0x02001013
  li s11,0xc0029073
  la s9,readonly_csr
readonly_csr: csrw cycle,t0
  li s11,0x7b0022f3
  la s9,debug_csr
debug_csr: csrr t0,0x7b0
  li s10,0
  la t2,unaligned_target
  addi t2,t2,2
  mv s11,t2
  la s9,unaligned_target
unaligned_target: jalr zero,0(t2)
  li t0,6
  bne s7,t0,fail
  li t1,15
  li t2,21
  add t3,t1,t2
  li t4,36
  bne t3,t4,fail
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
