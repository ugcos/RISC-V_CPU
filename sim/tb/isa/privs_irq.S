// S-level interrupts (run_cpu.py --atomic --privu --privs --irq --traps 13, RTL only; the TB raises MEI when
// the store to 0x80001fe0 is accepted). Every taken interrupt appends its cause to a log at 0x80001c00, which M
// checks at the end against the expected order:
//  B. S with SIE=0: a pending delegated SSIP is not taken until SIE is set (cause 1).
//  C. STIP written by M (the OpenSBI timer path) is taken in S with SIE=1 (cause 5).
//  D. in U a delegated S interrupt is always enabled, even with SIE=0 (cause 1).
//  F. in S an undelegated MEI is taken although mstatus.MIE=0 (priv < M) and before the disabled SSIP (11, 1).
//  G. SSIP and STIP both pending when SIE is set: SSI before STI (1, 5).
//  A. a delegated S interrupt is never taken in M (checked by the log content).
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
_start:
  la t0,m_trap
  csrw mtvec,t0
  j main
// ---------------- M: interrupts are logged; ECALL a7=0x7777 does mip &= ~s3, mip |= s4; a7=0x6666 returns to M
.org 0x100
m_trap:
  csrr t5,mcause
  bgez t5,1f
  andi t5,t5,31
  sw t5,0(s1)
  addi s1,s1,4
  mret
1:li t4,0x7777
  bne a7,t4,2f
  csrc mip,s3
  csrs mip,s4
  j 3f
2:li t4,0x6666
  bne a7,t4,fail
  li t4,0x1800
  csrs mstatus,t4
3:li a7,0
  csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  mret
// ---------------- S: interrupts are logged and cleared; U ECALL a7=0x5555 returns to S
.org 0x180
s_trap:
  csrr t5,scause
  bgez t5,4f
  andi t5,t5,31
  sw t5,0(s1)
  addi s1,s1,4
  li t4,1
  bne t5,t4,1f
  csrci sip,2               // SSIP is writable through sip
  sret
1:li t4,5
  bne t5,t4,fail
  li s3,0x20                // STIP is read-only in sip: ask M to clear it
  li s4,0
  li a7,0x7777
  ecall
  sret
4:li t4,8
  bne t5,t4,fail
  li t4,0x5555
  bne a7,t4,fail
  li a7,0
  li t4,0x100
  csrs sstatus,t4
  csrr t5,sepc
  addi t5,t5,4
  csrw sepc,t5
  sret
.org 0x280
main:
  li s1,0x80001c00
  li a7,0
  la t0,s_trap
  csrw stvec,t0
  li t0,0x222
  csrw mideleg,t0
  li t0,0x100
  csrw medeleg,t0
  li t0,0xa22               // SSIE STIE SEIE MEIE
  csrw mie,t0
  // A. M with a pending delegated SSIP: not taken
  csrsi mip,2
  nop
  nop
  nop
  csrci mip,2
  // B. enter S with SIE=0
  li t0,0x1800
  csrc mstatus,t0
  li t0,0x0800
  csrs mstatus,t0
  la t0,super
  csrw mepc,t0
  mret
super:
  csrsi sip,2
  nop
  nop
  nop
  csrsi sstatus,2           // -> SSI (1)
  // C. SIE=1: M sets STIP -> STI (5) on return to S
  li s3,0
  li s4,0x20
  li a7,0x7777
  ecall
  // D. SIE=0, SSIP pending, SRET into U -> SSI (1) in U
  csrci sstatus,2
  csrsi sip,2
  li t0,0x100
  csrc sstatus,t0
  la t0,user
  csrw sepc,t0
  sret
user:
  nop
  li a7,0x5555
  ecall                     // back to S (SIE is 1 again: SPIE was set by the S handler's SRET)
  // F. SIE=0, SSIP pending; MEI from the TB is taken first (11), then SSI when SIE is set (1)
  csrci sstatus,2
  csrsi sip,2
  li t0,0x80001fe0
  li t1,1
  sw t1,0(t0)
  nop
  nop
  nop
  nop
  csrsi sstatus,2
  // G. SIE=0, SSIP and STIP pending; setting SIE takes SSI (1) then STI (5)
  csrci sstatus,2
  csrsi sip,2
  li s3,0
  li s4,0x20
  li a7,0x7777
  ecall
  csrsi sstatus,2
  nop
  // back to M
  li a7,0x6666
  ecall
  // ---- M: check the log
  li t0,0x80001c00
  li t1,0x80001c1c
  bne s1,t1,fail
  la t2,expected
5:lw t3,0(t0)
  lw t4,0(t2)
  bne t3,t4,fail
  addi t0,t0,4
  addi t2,t2,4
  bne t0,t1,5b
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
6:j 6b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
7:j 7b
.balign 4
expected:
  .word 1,5,1,11,1,1,5
