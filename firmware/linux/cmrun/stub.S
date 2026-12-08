/* cmrun stub, linked at 0xC000_0000 (DDR, executed through the I-cache) and started by rvmon 'B'
 * (M-mode, MIE = 0, FENCE.I done). Layout and control flow: docs/soc/cmrun.md.
 *   +0  start : DDR stack, DDR trap entry in mtvec, copy CoreMark into the local RAM, FENCE.I, jump 0x8000_0000
 *   +4  resume: CoreMark's cm_start.S jumps here after main returns (sp/gp are CoreMark's: both re-initialised)
 *   +8  trap  : mtvec target for any trap while the stub or CoreMark runs; CSRs saved first, own stack
 * resume and trap both end in stub_restore (rvmon's power-up image back into all four 8 KiB local RAM blocks,
 * read back), then handoff: interrupts off, mtvec = 0x8000_0000, FENCE.I, jump to rvmon's reset entry. */
.option norvc
.section .text.entry, "ax"
.globl _entry
.set STUB_STACK_TOP, 0xC0010000
.set TRAP_STACK_TOP, 0xC000F000
.set RVMON_ENTRY, 0x80000000
_entry:
  j start
  j resume
  j trap
start:
  csrci mstatus, 8
  csrw mie, zero
  li sp, STUB_STACK_TOP
  .option push
  .option norelax
  la gp, __global_pointer$
  .option pop
  la t0, trap_vec
  csrw mtvec, t0                  /* DDR trap entry before the local RAM is overwritten */
  call stub_start                 /* copy + read back; returns the CoreMark entry, or 0 on a copy error */
  beqz a0, handoff_restore
  fence
  fence.i
  jr a0
resume:
  csrci mstatus, 8
  li sp, STUB_STACK_TOP           /* CoreMark left sp/gp in the local RAM: re-initialise both */
  .option push
  .option norelax
  la gp, __global_pointer$
  .option pop
  la t0, trap_vec
  csrw mtvec, t0
  call stub_resume
  j handoff_restore
.balign 4
trap_vec:
trap:
  csrr t0, mcause                 /* CSRs first: nothing below touches them before they are saved */
  csrr t1, mepc
  csrr t2, mtval
  li sp, TRAP_STACK_TOP           /* separate DDR trap stack */
  .option push
  .option norelax
  la gp, __global_pointer$
  .option pop
  mv a0, t0
  mv a1, t1
  mv a2, t2
  call stub_trap                  /* records + prints; a second trap here only spins (stub_trap guards) */
handoff_restore:
  li sp, STUB_STACK_TOP
  call stub_restore
  csrw mie, zero
  csrw mstatus, zero
  li t0, RVMON_ENTRY
  csrw mtvec, t0                  /* rvmon sets its own mtvec at its 3rd instruction; until then, a trap restarts it */
  fence
  fence.i
  jr t0
