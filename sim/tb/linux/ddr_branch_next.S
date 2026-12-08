// Linux M4 regression on tb_cpu_ddr: a load-dependent conditional branch whose taken target is pc+4, paired
// with the next ALU instruction (kernel fs/dcache.c: lw a4,40(a5); beqz a4,.+4; mv a0,a5; jal ...). The branch is
// deferred to MEM; when taken, the paired instruction IS the target and must still execute. Code and data in
// DDR so the loads return late; self-checked and Spike-compared by run_cpu_ddr.py.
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
  la s0, data
  li s1, 0                  // index
  li s5, 32
  li s2, 0                  // sum of executed paired instructions
loop:
  slli t1, s1, 5
  add t3, s0, t1
  lw a4, 0(t3)
  li a0, -1
  beqz a4, 1f               // taken target == fallthrough (pc+4) whenever the word is 0
1:addi a0, s1, 1            // paired ALU: must always execute
  add s2, s2, a0
  addi s1, s1, 1
  blt s1, s5, loop
  li t0, 528                // 1 + 2 + ... + 32
  bne s2, t0, fail_d
  fence.i
  la t0, pass
  jr t0
fail_d:
  la t0, fail
  jr t0
.balign 32
data:                       // alternating 0 / nonzero words, one per 32-byte line
.rept 16
  .word 0, 0, 0, 0, 0, 0, 0, 0
  .word 5, 0, 0, 0, 0, 0, 0, 0
.endr
