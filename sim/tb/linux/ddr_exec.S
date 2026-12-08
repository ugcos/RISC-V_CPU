// Linux C3 CPU-level test (Spike-compared): code and data in the DDR window through cpu_mem_router.
// Memory (tb/linux/ddr.ld, tb_cpu_ddr): RAM 0x8000_0000 boot + trap handler; DDR 0xC000_0000-0xC00F_FFFF
// executable and D-cacheable, except the error page 0xC000_9000-0xC000_9FFF (SLVERR in RTL, unmapped in Spike).
// Covered: execution from DDR across many lines (64-bit fetch = two 32-bit reads, word order), calls and computed
// jumps into cold lines (redirects while fills are in flight), D-cacheable DDR loads/stores, DDR store then
// FENCE.I then execute new code (fresh area and an already-cached line), FENCE.I issued while the next line's
// fill is in flight (patched line), page-level fetch/load/store faults, execution at the last block of the
// window and a fetch just past it. With -DATOMIC: AMO/LR/SC on DDR data (needs AtomicA=1).
// Self-checks branch to fail (tohost=3); success writes tohost=1.
.option norvc
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.section .text.init, "ax"
_start:
  la t0, trap
  csrw mtvec, t0
  li sp, 0x80001f00
  li s10, 0                  // trap count
  li t0, 0xC0000000
  jr t0
.balign 64
// Expected trap: s2 = mcause, s3 = mepc, s4 = mtval; resume at s11.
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
ddr_start:                   // 0xC000_0000
  // 1. straight-line, order-sensitive arithmetic over several lines
  li a0, 1
  .rept 24
  addi a0, a0, 3
  slli a0, a0, 1
  xori a0, a0, 0x55
  srli a0, a0, 1
  .endr
  // 2. loop whose body spans three lines, summing 1..60
  li a1, 0
  li t0, 1
  li t1, 61
.balign 32
loop2:
  add a1, a1, t0
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  addi t0, t0, 1
  blt t0, t1, loop2
  li t2, 1830
  bne a1, t2, fail_d
  // 3. computed calls into 16 cold lines, permuted order, twice (second pass hits)
  li a2, 0
  li s1, 0
  li s5, 32
jt_loop:
  andi t0, s1, 15
  li t1, 5
  mul t0, t0, t1
  addi t0, t0, 3
  andi t0, t0, 15
  slli t0, t0, 6
  la t1, jt_base
  add t1, t1, t0
  jalr ra, 0(t1)
  addi s1, s1, 1
  blt s1, s5, jt_loop
  li t2, 240                 // 2 * (0+1+...+15)
  bne a2, t2, fail_d
  // 4. D-cacheable DDR data: loads, word/half/byte stores, reloads
  la s6, ddr_data
  lw t0, 0(s6)
  lw t1, 4(s6)
  add t2, t0, t1
  sw t2, 8(s6)
  sh t0, 12(s6)
  sb t1, 15(s6)
  lw t3, 8(s6)
  bne t3, t2, fail_d
  lw t4, 12(s6)
  lhu t5, 12(s6)
  lbu t6, 15(s6)
  sw t4, 16(s6)
  // 5. T2: execute a cached routine, rewrite it in DDR, FENCE.I, execute the new code
  la s7, code_buf
  jalr ra, 0(s7)
  li t0, 1
  bne a0, t0, fail_d
  li t0, 0x00200513          // addi a0, x0, 2
  sw t0, 0(s7)
  fence.i
  jalr ra, 0(s7)
  li t0, 2
  bne a0, t0, fail_d
  // 6. T1: write a routine into a never-executed DDR area, FENCE.I, execute it
  la s7, fresh
  li t0, 0x00700513          // addi a0, x0, 7
  sw t0, 0(s7)
  li t0, 0x00008067          // jalr x0, 0(ra)
  sw t0, 4(s7)
  fence.i
  jalr ra, 0(s7)
  li t0, 7
  bne a0, t0, fail_d
  // 7. T8: FENCE.I is the last word of a line; the next line (patched each pass) is being prefetched
  li s1, 0
  li a1, 0
  li s5, 12
t8_loop:
  addi t0, s1, 1
  slli t0, t0, 20
  li t1, 0x00058593          // addi a1, a1, 0
  or t0, t0, t1
  la t2, t8_patch
  sw t0, 0(t2)
  j t8_line
.balign 32
t8_line:
  nop
  nop
  nop
  nop
  nop
  nop
  nop
  fence.i
t8_patch:
  addi a1, a1, 0
  addi s1, s1, 1
  blt s1, s5, t8_loop
  li t0, 78                  // 1+2+...+12
  bne a1, t0, fail_d
#ifdef ATOMIC
  // 8. A extension on D-cacheable DDR data
  la t0, amo_word
  li t1, 5
  amoadd.w.aqrl a3, t1, (t0)
  amoswap.w.rl a4, t1, (t0)
  lr.w a5, (t0)
  addi a5, a5, 1
  sc.w a6, a5, (t0)
  bnez a6, fail_d
  lw a7, 0(t0)
  li t1, 6
  bne a7, t1, fail_d
#endif
  // 9. page-level faults: fetch, load, store in the error page
  li s2, 1
  li s3, 0xC0009000
  li s4, 0xC0009000
  la s11, after_fetch_fault
  jr s3
after_fetch_fault:
  li s2, 5
  la s3, load_fault
  li s4, 0xC0009010
  la s11, after_load_fault
load_fault:
  lw t0, 0(s4)
after_load_fault:
  li s2, 7
  la s3, store_fault
  li s4, 0xC0009020
  la s11, after_store_fault
store_fault:
  sw t0, 0(s4)
after_store_fault:
  // 10. last 8-byte block of the window, then a fetch just past it
  li t0, 0xC00FFFF8
  jalr ra, 0(t0)
  li s2, 1
  li s3, 0xC0100000
  li s4, 0xC0100000
  la s11, after_limit
  jr s3
after_limit:
  li t0, 4
  bne s10, t0, fail_d
  la t0, pass
  jr t0
fail_d:
  la t0, fail
  jr t0
.org 0x3000
jt_base:
.irp k, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
.org 0x3000 + \k * 0x40
  addi a2, a2, \k
  ret
.endr
.org 0x4000
ddr_data:
  .word 0x11223344, 0x01020304, 0, 0, 0, 0, 0, 0
.org 0x4100
amo_word:
  .word 0
.org 0x6000
code_buf:
  addi a0, x0, 1
  ret
.org 0x7000
fresh:
  .word 0, 0

.section .ddrhi, "ax"        // 0xC00F_FFF8 (tb/linux/ddr.ld)
  nop
  ret
