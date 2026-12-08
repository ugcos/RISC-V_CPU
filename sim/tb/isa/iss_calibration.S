/* Standalone ISS calibration, not CPU RTL qualification. No C or host syscalls. */
.option norvc
.section .text.init
.globl _start
_start:
  la t0, trap_entry
  csrw mtvec, t0
  li s0, 0
  li a0, -7
  li a1, 3
  mul a2, a0, a1
  li t1, -21
  bne a2, t1, fail
  div a3, a0, a1
  li t1, -2
  bne a3, t1, fail
  rem a4, a0, a1
  li t1, -1
  bne a4, t1, fail
  li t0, 0x12345678
  csrw mscratch, t0
  csrr t1, mscratch
  bne t0, t1, fail
  csrr t0, misa
  li t1, 0x40001100
  bne t0, t1, fail
  fence.i
  ecall
  li t0, 1
  bne s0, t0, fail
  /* Illegal informative mtval is separately calibrated; do not normalize it. */
  .word 0xabcd0001
  li t0, 2
  bne s0, t0, fail
  la t0, tohost
  li t1, 1
  sw t1, 0(t0)
1: j 1b
fail:
  la t0, tohost
  li t1, 3
  sw t1, 0(t0)
2: j 2b
.balign 4
trap_entry:
  csrr t2, mcause
  beqz s0, ecall_trap
  li t3, 2
  bne t2, t3, fail
  csrr t2, mtval
  la t3, observed_mtval
  sw t2, 0(t3)
  j return_trap
ecall_trap:
  li t3, 11
  bne t2, t3, fail
return_trap:
  addi s0, s0, 1
  csrr t2, mepc
  addi t2, t2, 4
  csrw mepc, t2
  mret
.section .data
.balign 4
.globl observed_mtval
observed_mtval: .word 0
.section .tohost,"aw",@progbits
.balign 8
.globl tohost, fromhost
tohost: .dword 0
fromhost: .dword 0
