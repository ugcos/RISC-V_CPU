// I-cache 32 KiB candidate (docs/linux/PERF_NEXT.md 4.6): FENCE.I must invalidate every set, including sets >= 256
// that only exist at 32 KiB (way = 16 KiB, set index addr[13:5]). Routines "addi a0, x0, imm; ret" are written at run
// time (Spike-compared, tb_cpu_ddr): T0 0xC0002100 / T1 0xC0006100 / T2 0xC000A100 share set 264 (3 tags > 2 ways),
// T3 0xC0003FE0 / T4 0xC0007FE0 share the last set 511. Both ways of a high set are filled, the code is rewritten,
// FENCE.I, and every routine must return the new value; then T2 evicts and the others refill. Also valid at 16 KiB.
// Memory: tb/linux/ddr.ld (boot in local RAM, test code in .ddr below the error page 0xC000_9000).
// Self-checks branch to fail (tohost=3); success writes tohost=1.
.option norvc
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.section .text.init, "ax"
_start:
  la t0, fail
  csrw mtvec, t0
  li t0, 0xC0000000
  jr t0
fail:
  li t0, 3
  li t1, 0x80001ff0
  sw t0, 0(t1)
1: j 1b

// a2 = routine address, a3 = imm: write "addi a0, x0, imm; jalr x0, 0(ra)"
.macro PUT addr, imm
  li a2, \addr
  li a3, ((\imm & 0xfff) << 20) | 0x513
  sw a3, 0(a2)
  li a3, 0x00008067
  sw a3, 4(a2)
.endm
// call the routine at addr and require a0 == imm
.macro RUN addr, imm
  li a2, \addr
  li a0, -1
  jalr ra, 0(a2)
  li a3, \imm
  bne a0, a3, dfail
.endm

.section .ddr, "ax"
ddr_start:
  j 1f
dfail:                       // .ddr is out of branch range of fail in local RAM
  la t0, fail
  jr t0
1:
  // A: first versions, both ways of set 264 and of set 511
  PUT 0xC0002100, 0x11
  PUT 0xC0006100, 0x22
  PUT 0xC000A100, 0x33
  PUT 0xC0003FE0, 0x44
  PUT 0xC0007FE0, 0x55
  fence.i
  RUN 0xC0002100, 0x11
  RUN 0xC0006100, 0x22
  RUN 0xC0002100, 0x11       // hits, both ways resident
  RUN 0xC0006100, 0x22
  RUN 0xC0003FE0, 0x44
  RUN 0xC0007FE0, 0x55
  RUN 0xC0003FE0, 0x44
  // B: rewrite the resident routines, FENCE.I, the new code must run
  PUT 0xC0002100, 0x111
  PUT 0xC0006100, 0x122
  PUT 0xC0003FE0, 0x144
  PUT 0xC0007FE0, 0x155
  fence.i
  RUN 0xC0006100, 0x122
  RUN 0xC0002100, 0x111
  RUN 0xC0007FE0, 0x155
  RUN 0xC0003FE0, 0x144
  // C: replacement in set 264 (third tag), refills
  RUN 0xC000A100, 0x33
  RUN 0xC0002100, 0x111
  RUN 0xC0006100, 0x122
  RUN 0xC000A100, 0x33
  // D: second rewrite of all five without touching them first, FENCE.I
  PUT 0xC0002100, 0x211
  PUT 0xC0006100, 0x222
  PUT 0xC000A100, 0x233
  PUT 0xC0003FE0, 0x244
  PUT 0xC0007FE0, 0x255
  fence.i
  RUN 0xC000A100, 0x233
  RUN 0xC0006100, 0x222
  RUN 0xC0002100, 0x211
  RUN 0xC0003FE0, 0x244
  RUN 0xC0007FE0, 0x255
  li t0, 1
  li t1, 0x80001ff0
  sw t0, 0(t1)
1: j 1b
