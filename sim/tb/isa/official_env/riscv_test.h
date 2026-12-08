/* V2 M-only platform adapter. Upstream test bodies/macros remain unchanged.
 * Startup initializes all GPRs for deterministic CPU/ISS comparison, sets an
 * M trap vector and performs a real FENCE.I. Unexpected traps report failure.
 * This is not the upstream privileged p/v environment or an ISA certification.
 */
#ifndef V2_RISCV_TEST_H
#define V2_RISCV_TEST_H
#define RVTEST_RV32U
#define RVTEST_RV64U
#define TESTNUM gp
#define RVTEST_CODE_BEGIN \
  .option norvc; .section .text.init; .globl _start,tohost,fromhost; \
  .set tohost,0x80001ff0; .set fromhost,0x80001ff8; \
_start: la t0,v2_unexpected_trap; csrw mtvec,t0; j v2_test_start; \
  .org 0x100; \
v2_unexpected_trap: li t0,0x80001ff0; li t1,3; sw t1,0(t0); j v2_unexpected_trap; \
  .org 0x200; \
v2_test_start: \
  li x1,0; li x2,0; li x3,0; li x4,0; li x5,0; li x6,0; li x7,0; \
  li x8,0; li x9,0; li x10,0; li x11,0; li x12,0; li x13,0; li x14,0; \
  li x15,0; li x16,0; li x17,0; li x18,0; li x19,0; li x20,0; li x21,0; \
  li x22,0; li x23,0; li x24,0; li x25,0; li x26,0; li x27,0; li x28,0; \
  li x29,0; li x30,0; li x31,0; fence.i;
#define RVTEST_CODE_END
#define RVTEST_PASS \
  li t0,0x80001ff0; li t1,1; sw t1,0(t0); v2_pass_stop: j v2_pass_stop;
#define RVTEST_FAIL \
  li t0,0x80001ff0; slli t1,TESTNUM,1; ori t1,t1,1; sw t1,0(t0); \
  v2_fail_stop: j v2_fail_stop;
#define RVTEST_DATA_BEGIN .balign 16; .global begin_signature; begin_signature:
#define RVTEST_DATA_END .balign 16; .global end_signature; end_signature:
#endif
