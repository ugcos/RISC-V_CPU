// Linux M4 regression on tb_cpu_ddr (code and data in the DDR window, as in the kernel): two adjacent
// load-dependent conditional branches (kernel __dequeue_entity: lw a0,16(t3); lw a3,12(t3); beqz a0,L1;
// beqz a3,L2). Training entries (a0 = 1, a3 = 1) teach the predictor "both not taken"; test entries
// (a0 = 0, a3 = 0) must reach L1: the older branch (deferred in MEM, mispredicted) wins, and the younger one,
// which enters MEM in the same cycle and is killed there, must not redirect (M4 kernel failure, 2026-10-27). Each entry sits in its own 32-byte line so the
// loads miss and return late. Totals are self-checked; run_cpu_ddr.py also compares every retirement with Spike.
.option norvc
.option norelax
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.section .text.init, "ax"
_start:
  la t0, fail
  csrw mtvec, t0
  li t0, 0xC0000000
  jr t0
pass:
  li t0, 1
  li t1, 0x80001ff0
  sw t0, 0(t1)
1: j 1b
fail:
  li t0, 3
  li t1, 0x80001ff0
  sw t0, 0(t1)
2: j 2b
.section .ddr, "ax"
  li s6, 3                  // rounds (later rounds hit in the D-cache with a trained predictor)
round:
  li s2, 0
  li s3, 0
  li s4, 0
  la s0, pattern
  li s1, 0
  li s5, 48
loop:
  slli t1, s1, 5
  add t3, s0, t1
  lw a0, 16(t3)
  lw a3, 12(t3)
  beqz a0, L1
  beqz a3, L2
  addi s4, s4, 1
  j next
L1:
  addi s2, s2, 1
  j next
L2:
  addi s3, s3, 1
next:
  addi s1, s1, 1
  blt s1, s5, loop
  li t0, 16
  bne s2, t0, fail_d
  bnez s3, fail_d
  li t0, 32
  bne s4, t0, fail_d
  addi s6, s6, -1
  bnez s6, round
  fence.i
  la t0, pass
  jr t0
fail_d:
  la t0, fail
  jr t0
.balign 32
pattern:                    // 16 x (train, train, test): a3 = word 3, a0 = word 4
.rept 16
  .word 0, 0, 0, 1, 1, 0, 0, 0
  .word 0, 0, 0, 1, 1, 0, 0, 0
  .word 0, 0, 0, 0, 0, 0, 0, 0
.endr
