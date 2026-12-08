/* CoreMark entry in the 32 KiB local RAM when started by the cmrun stub (stub.S). Unlike
 * firmware/interactive/start.S it leaves mtvec alone (the stub has pointed it at its DDR trap entry, so a trap
 * inside CoreMark is handled from DDR, never from the local RAM CoreMark has overwritten), paints the stack
 * area for the high-water check, and returns to the stub instead of spinning. */
.option norvc
.section .text.start
.globl _start
.set CM_STACK_LO, 0x80007800
.set CM_STACK_TOP, 0x80007f00
.set STUB_RESUME, 0xC0000004
_start:
  .option push
  .option norelax
  la gp,__global_pointer$
  .option pop
  li sp,CM_STACK_TOP
  la t0,__bss_start
  la t1,__bss_end
1:beq t0,t1,2f
  sw zero,0(t0)
  addi t0,t0,4
  j 1b
2:li t0,CM_STACK_LO              /* stack paint, outside the timed region */
  li t1,CM_STACK_TOP
  li t2,0x5ca1ab1e
3:beq t0,t1,4f
  sw t2,0(t0)
  addi t0,t0,4
  j 3b
4:
#ifdef CMRUN_TRAP_TEST
  csrw cycle,zero                  /* read-only CSR: illegal instruction, mcause 2 -> stub trap path */
#endif
  li a0,0
  li a1,0
  call main
  li t0,STUB_RESUME
  jr t0
