// D-cache way self-test in the D-cacheable DDR window (docs/linux/PERF_B1_DCACHE.md, D-cache RAM mapping).
// Target fault (T078 board, 2026-10-22): a D-cache hit returns the other way's word at the same index; RTL and gate
// sims do not show it, so the test runs on the board from DDR (rvmon 'L' + 'B', scripts/linux/rvload.ps1 -BootWait*).
// Ways = 2, STRIDE = DBYTES / 2 (one way): A + k*STRIDE (k = 0..3) share the set index and differ in the tag.
// Region [BASE, BASE + 4*STRIDE) must lie inside the D-cacheable window: board [0xC000_0000, 0xD000_0000),
// tb_cpu_ddr [0xC000_0000, 0xC010_0000) minus the error page 0xC000_9000; BASE = 0xC008_0000 is inside both.
// Pattern(a, salt) = (a * 0x9e3779b1) ^ salt (unique per word). Errors are counted, not stopped on.
//   P1 word stores, all 4 tags (write-through, no allocate)
//   P2 D invalidate, then per word: A0, A1, A0, A1 (two misses per line, the rest hits in both ways)
//      cache counters: dmisses == 2*lines, dhits == 4*words - 2*lines
//   P3 capacity: re-read tags 0 and 1 (= DBYTES): dmisses == 0, dhits == 2*words
//   P4 replacement per word: A2 A1 A0 A3 A2 A0 (LRU victims, refills)
//   P5 byte stores (sb) interleaved between A0 and A1 while both lines are resident, then read back
//   P6 half stores (sh), same
//   P7 read back all 4 tags (tags 0/1 hold the P6 salt, tags 2/3 the P1 salt)
//   P8 (BOARD) cycles of 256 hit loads alternating A0/A1
// -DNOCSR skips the cache CSR (0x4000_0100, not mapped in Spike) for the Spike-compared run.
// Result: BOARD prints "DTEST ..." lines then "DTEST PASS" / "DTEST FAIL" and "DTEST END"; otherwise tohost 1 / 3.
.option norvc
#ifndef DBYTES
#define DBYTES 4096
#endif
#define STRIDE (DBYTES / 2)
#define NW (STRIDE / 4)
#define NL (STRIDE / 32)
#define BASE 0xC0080000
#define SALT1 0x12345678
#define SALT2 0x0badf00d
#define SALT3 0x5a5a1234
#define CSR 0x40000100
#define UART 0x40002000

// rd = pattern(addr, salt)
.macro PAT rd, addr, salt
  mul \rd, \addr, s10
  xor \rd, \rd, \salt
.endm
// t3 = lw (addr); compare with pattern(addr, salt) (clobbers t3, t4, a0-a2)
.macro CHK addr, salt
  lw t3, 0(\addr)
  PAT t4, \addr, \salt
  beq t3, t4, 98f
  mv a0, \addr
  mv a1, t4
  mv a2, t3
  jal ra, err
98:
.endm
// t3 = cache counter at CSR+off
.macro CNT rd, off
#ifdef NOCSR
  li \rd, 0
#else
  li t3, CSR
  lw \rd, \off(t3)
#endif
.endm

#ifdef BOARD
.section .ddr, "ax"
.globl _start
_start:
  la t0, trap
  csrw mtvec, t0
#else
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.section .text.init, "ax"
_start:
  la t0, trap
  csrw mtvec, t0
  li t0, 0xC0000000
  jr t0
trap:
  li t0, 3
  li t1, 0x80001ff0
  sw t0, 0(t1)
1: j 1b
.section .ddr, "ax"
#endif
main:
  li s0, BASE
  li s1, STRIDE
  li s3, SALT1
  li s9, 0                   // error count
  li s10, 0x9e3779b1
  li s4, 1                   // phase
// P1: word stores, tags 0..3
  mv t0, s0
  slli t1, s1, 2
  add t1, t1, s0
1: PAT t2, t0, s3
  sw t2, 0(t0)
  addi t0, t0, 4
  blt t0, t1, 1b
  fence
// P2: invalidate D, pair reads A0 A1 A0 A1
  li s4, 2
#ifndef NOCSR
  li t3, CSR
  li t4, 0x15                // invalidate | global | D
  sw t4, 0(t3)
#endif
  CNT a3, 0x18
  CNT a4, 0x1c
  mv t0, s0
  add t1, s0, s1
1: add t2, t0, s1
  CHK t0, s3
  CHK t2, s3
  CHK t0, s3
  CHK t2, s3
  addi t0, t0, 4
  blt t0, t1, 1b
  CNT t5, 0x18
  CNT t6, 0x1c
#ifndef NOCSR
  sub a1, t6, a4             // misses
  li a2, 2*NL
  li a0, 0x2000002
  beq a1, a2, 2f
  jal ra, cnterr
2: sub a1, t5, a3            // hits
  li a2, 4*NW - 2*NL
  li a0, 0x2000001
  beq a1, a2, 2f
  jal ra, cnterr
2:
#endif
// P3: capacity, tags 0 and 1 again (all hits)
  li s4, 3
  CNT a3, 0x18
  CNT a4, 0x1c
  mv t0, s0
  slli t1, s1, 1
  add t1, t1, s0
1: CHK t0, s3
  addi t0, t0, 4
  blt t0, t1, 1b
  CNT t5, 0x18
  CNT t6, 0x1c
#ifndef NOCSR
  sub a1, t6, a4
  li a2, 0
  li a0, 0x3000002
  beq a1, a2, 2f
  jal ra, cnterr
2: sub a1, t5, a3
  li a2, 2*NW
  li a0, 0x3000001
  beq a1, a2, 2f
  jal ra, cnterr
2:
#endif
// P4: replacement A2 A1 A0 A3 A2 A0
  li s4, 4
  mv t0, s0
  add t1, s0, s1
1: slli t5, s1, 1
  add t5, t5, t0             // A2
  CHK t5, s3
  add t2, t0, s1             // A1
  CHK t2, s3
  CHK t0, s3
  add t6, t5, s1             // A3
  CHK t6, s3
  CHK t5, s3
  CHK t0, s3
  addi t0, t0, 4
  blt t0, t1, 1b
// P5: byte stores interleaved A0/A1 (both resident), salt 2
  li s4, 5
  li s3, SALT2
  li s11, SALT1
  mv t0, s0
  add t1, s0, s1
1: add t2, t0, s1
  CHK t0, s11                 // make both lines resident (and check the old value)
  CHK t2, s11
  PAT t5, t0, s3
  PAT t6, t2, s3
  sb t5, 0(t0)
  sb t6, 0(t2)
  srli a3, t5, 8
  srli a4, t6, 8
  sb a3, 1(t0)
  sb a4, 1(t2)
  srli a3, t5, 16
  srli a4, t6, 16
  sb a3, 2(t0)
  sb a4, 2(t2)
  srli a3, t5, 24
  srli a4, t6, 24
  sb a3, 3(t0)
  sb a4, 3(t2)
  CHK t2, s3
  CHK t0, s3
  addi t0, t0, 4
  blt t0, t1, 1b
// P6: half stores, salt 3
  li s4, 6
  li s11, SALT2
  li s3, SALT3
  mv t0, s0
  add t1, s0, s1
1: add t2, t0, s1
  CHK t0, s11
  CHK t2, s11
  PAT t5, t0, s3
  PAT t6, t2, s3
  sh t6, 0(t2)
  sh t5, 0(t0)
  srli a3, t5, 16
  srli a4, t6, 16
  sh a4, 2(t2)
  sh a3, 2(t0)
  CHK t0, s3
  CHK t2, s3
  addi t0, t0, 4
  blt t0, t1, 1b
// P7: read back everything: tags 0/1 salt 3, tags 2/3 salt 1
  li s4, 7
  mv t0, s0
  slli t1, s1, 1
  add t1, t1, s0
1: CHK t0, s3
  addi t0, t0, 4
  blt t0, t1, 1b
  li s3, SALT1
  slli t1, s1, 2
  add t1, t1, s0
1: CHK t0, s3
  addi t0, t0, 4
  blt t0, t1, 1b
#ifdef BOARD
// P8: 256 hit loads alternating A0/A1 (both lines touched first); s2/s11 only, s5-s8 hold the first error
  li s4, 8
  add t2, s0, s1
  lw t3, 0(s0)
  lw t3, 0(t2)
  li t0, 128
  csrr s2, mcycle
1: lw t3, 0(s0)
  lw t3, 0(t2)
  addi t0, t0, -1
  bnez t0, 1b
  csrr s11, mcycle
  sub s11, s11, s2
  la a0, m_head
  jal ra, puts
  li a0, DBYTES
  jal ra, puthex
  la a0, m_stride
  jal ra, puts
  mv a0, s1
  jal ra, puthex
  la a0, m_base
  jal ra, puts
  mv a0, s0
  jal ra, puthex
  la a0, m_cyc
  jal ra, puts
  mv a0, s11
  jal ra, puthex
  la a0, m_err
  jal ra, puts
  mv a0, s9
  jal ra, puthex
  beqz s9, 3f
  la a0, m_first
  jal ra, puts
  mv a0, s8
  jal ra, puthex
  li a0, ' '
  jal ra, putc
  mv a0, s5
  jal ra, puthex
  li a0, ' '
  jal ra, putc
  mv a0, s6
  jal ra, puthex
  li a0, ' '
  jal ra, putc
  mv a0, s7
  jal ra, puthex
3: la a0, m_pass
  beqz s9, 4f
  la a0, m_fail
4: jal ra, puts
  la a0, m_end
  jal ra, puts
5: j 5b
#else
  li t0, 1
  beqz s9, 1f
  li t0, 3
1: li t1, 0x80001ff0
  sw t0, 0(t1)
2: j 2b
#endif

// err(a0 = addr, a1 = expected, a2 = got): first error -> s8 phase, s5 addr, s6 expected, s7 got; s9++.
// The BOARD summary prints s8 s5 s6 s7; counter baselines use a3/a4 and P8 s2/s11, so these stay intact.
err:
  bnez s9, 1f
  mv s8, s4
  mv s5, a0
  mv s6, a1
  mv s7, a2
1: addi s9, s9, 1
  ret
// cnterr(a0 = code, a1 = got, a2 = expected): counter check failed (logged like a data error, addr = code)
cnterr:
  mv t3, a1
  mv a1, a2
  mv a2, t3
  j err

#ifdef BOARD
putc:
  li t3, UART
1: lw t4, 20(t3)
  andi t4, t4, 0x20
  beqz t4, 1b
  sw a0, 0(t3)
  ret
puts:
  mv a5, ra
  mv a6, a0
1: lbu a0, 0(a6)
  beqz a0, 2f
  jal ra, putc
  addi a6, a6, 1
  j 1b
2: mv ra, a5
  ret
puthex:
  mv a5, ra
  mv a6, a0
  li a7, 28
1: srl a0, a6, a7
  andi a0, a0, 15
  li t3, 10
  blt a0, t3, 2f
  addi a0, a0, 'a' - 10 - '0'
2: addi a0, a0, '0'
  jal ra, putc
  addi a7, a7, -4
  bgez a7, 1b
  mv ra, a5
  ret
.balign 4
trap:
  la a0, m_trap
  jal ra, puts
  csrr a0, mcause
  jal ra, puthex
  li a0, ' '
  jal ra, putc
  csrr a0, mepc
  jal ra, puthex
  li a0, ' '
  jal ra, putc
  csrr a0, mtval
  jal ra, puthex
  la a0, m_fail
  jal ra, puts
  la a0, m_end
  jal ra, puts
1: j 1b
m_head: .asciz "\r\nDTEST dbytes="
m_stride: .asciz " stride="
m_base: .asciz " base="
m_cyc: .asciz "\r\nDTEST hit256_cycles="
m_err: .asciz "\r\nDTEST errors="
m_first: .asciz " first(phase addr exp got)="
m_trap: .asciz "\r\nDTEST TRAP mcause/mepc/mtval="
m_pass: .asciz "\r\nDTEST PASS"
m_fail: .asciz "\r\nDTEST FAIL"
m_end: .asciz "\r\nDTEST END\r\n"
#endif
