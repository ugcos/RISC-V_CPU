// Linux M4 regression (tb_cpu variant; the failing timing needs DDR latency, see tb/linux/ddr_branch_pair.S): two adjacent load-dependent conditional branches, as in the kernel's rb-tree erase
// (__dequeue_entity: lw a0,16(t3); lw a3,12(t3); beqz a0,L1; beqz a3,L2). The predictor is first trained with
// a0 != 0, a3 == 0 (first branch not taken, second taken); then a0 == 0, a3 == 0: the OLDER branch must win
// (go to L1), the younger one must never redirect. Data words alternate per iteration so the loads also miss
// and return late. Every iteration counts which label was reached; the totals are checked at the end (and the
// whole run is compared with Spike by run_cpu.py --iss).
.option norvc
.section .text.init
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
_start:
  la t0, fail
  csrw mtvec, t0
  li s2, 0                  // reached L1
  li s3, 0                  // reached L2
  li s4, 0                  // reached fallthrough
  la s0, pattern
  li s1, 0                  // index
  li s5, 24                 // entries
loop:
  slli t1, s1, 5            // one 32-byte line per entry: every load misses first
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
  // pattern: entries 0..15 train (a0=1, a3=0 -> L2), 16..23 test (a0=0, a3=0 -> L1)
  li t0, 8
  bne s2, t0, fail
  li t0, 16
  bne s3, t0, fail
  bnez s4, fail
  fence.i                   // tb_cpu requires one FENCE per run
  li t0, 1
  li t1, tohost
  sw t0, 0(t1)
1: j 1b
fail:
  li t0, 3
  li t1, tohost
  sw t0, 0(t1)
2: j 2b
.balign 32
pattern:
.rept 16
  .word 0, 0, 0, 0, 1, 0, 0, 0     // +12 = a3 = 0, +16 = a0 = 1
.endr
.rept 8
  .word 0, 0, 0, 0, 0, 0, 0, 0     // a3 = 0, a0 = 0
.endr
