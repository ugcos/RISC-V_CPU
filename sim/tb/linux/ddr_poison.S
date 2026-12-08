// Linux C3 CPU-level test (RTL self-check): word-level read errors in the DDR window. tb_cpu_ddr is run with
// +poison0..6 = C0008004 C0008104 C0008200 C0008300 C0008304 C0008418 C0008800 (scripts/run_cpu_ddr.py); each
// poisoned word answers SLVERR on its own 32-bit read. Spike cannot map 4-byte holes, so this program checks
// itself: every trap must match the expected mcause/mepc/mtval (s2/s3/s4), and the trap count must be 4.
//   a: block 8000: word0 `j` executes, word1 poisoned and never executed      -> no trap
//   b: block 8100: word0 executes, word1 poisoned and executed                -> fetch fault at C0008104
//   c: block 8200: word0 poisoned                                             -> fetch fault at C0008200
//   d: block 8300: both words poisoned                                        -> fetch fault at C0008300
//   e: line 8400: 8418 poisoned, 8400..8414 executed twice, 8418 never        -> no trap (line not kept: refill)
//   f: load of poisoned C0008800 -> load fault (5); load of C0008804 in the same line -> correct data
.option norvc
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.section .text.init, "ax"
_start:
  la t0, trap
  csrw mtvec, t0
  li s10, 0
  li t0, 0xC0000000
  jr t0
.balign 64
trap:
  addi s10, s10, 1
  csrr t3, mcause
  bne t3, s2, fail
  csrr t3, mepc
  bne t3, s3, fail
  csrr t3, mtval
  bne t3, s4, fail
  csrw mepc, s11
  mret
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
  // a
  li t0, 0xC0008000
  jalr ra, 0(t0)
  // b
  li s2, 1
  li s3, 0xC0008104
  li s4, 0xC0008104
  la s11, after_b
  li t0, 0xC0008100
  jr t0
after_b:
  // c
  li s3, 0xC0008200
  li s4, 0xC0008200
  la s11, after_c
  jr s3
after_c:
  // d
  li s3, 0xC0008300
  li s4, 0xC0008300
  la s11, after_d
  jr s3
after_d:
  // e (twice)
  li t0, 0xC0008400
  jalr ra, 0(t0)
  li t0, 0xC0008400
  jalr ra, 0(t0)
  // f
  li s2, 5
  li s4, 0xC0008800
  la s3, load_f
  la s11, after_f
load_f:
  lw t0, 0(s4)
after_f:
  lw t1, 4(s4)
  li t2, 0x5A5A1234
  bne t1, t2, fail_d
  li t0, 4
  bne s10, t0, fail_d
  la t0, pass
  jr t0
fail_d:
  la t0, fail
  jr t0
.org 0x8000
  ret                         // 8000 (word1 at 8004 poisoned)
  .word 0
.org 0x8100
  nop                         // 8100; 8104 poisoned
  .word 0
.org 0x8200
  .word 0, 0                  // both blocks poisoned per the list (c: 8200; d: 8300, 8304)
.org 0x8300
  .word 0, 0
.org 0x8400
  nop
  nop
  nop
  nop
  nop
  ret                         // 8414
  .word 0                     // 8418 poisoned
  .word 0
.org 0x8800
  .word 0x11111111, 0x5A5A1234
