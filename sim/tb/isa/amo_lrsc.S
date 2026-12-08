// A extension directed test (run_cpu.py --atomic --iss): every AMO op and aq/rl form,
// LR/SC success/failure rules, interaction with the store buffer (same/different word,
// byte stores, back-to-back), result forwarding, rd=x0, and precise faults (no rd write,
// no memory change). Kept under Spike's 5000-step reservation yield (see run_official_isa).
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
#define CHECK(reg,val) li t6,val; bne reg,t6,fail
#define TRAP(cause,tval,label) li s10,cause; li s11,tval; la s9,label
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
// Expected-trap handler: cause/tval/epc must match s10/s11/s9; resume at epc+4.
trap_entry:
  csrr t5,mcause
  bne t5,s10,fail
  csrr t5,mtval
  bne t5,s11,fail
  csrr t5,mepc
  bne t5,s9,fail
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s0,0x80001800
  // ---- 1. every AMO op, result = old value, memory = op(old, rs2)
  li t0,5; sw t0,0(s0)
  li t1,7;  amoswap.w a0,t1,(s0); CHECK(a0,5)
  li t1,3;  amoadd.w  a0,t1,(s0); CHECK(a0,7)
  li t1,15; amoxor.w  a0,t1,(s0); CHECK(a0,10)
  li t1,6;  amoand.w  a0,t1,(s0); CHECK(a0,5)
  li t1,9;  amoor.w   a0,t1,(s0); CHECK(a0,4)
  li t1,-1; amomin.w  a0,t1,(s0); CHECK(a0,13)
  li t1,2;  amomax.w  a0,t1,(s0); CHECK(a0,-1)
  li t1,-1; amominu.w a0,t1,(s0); CHECK(a0,2)
  li t1,-1; amomaxu.w a0,t1,(s0); CHECK(a0,2)
  lw a1,0(s0); CHECK(a1,-1)
  li t1,0x80000000; amomin.w a0,t1,(s0); CHECK(a0,-1)
  li t1,1; amomaxu.w a0,t1,(s0); CHECK(a0,0x80000000)
  lw a1,0(s0); CHECK(a1,0x80000000)
  // ---- 2. aq/rl forms (all serialized; results must be ordinary)
  sw zero,4(s0)
  addi s1,s0,4
  li t1,1
  amoadd.w.aq   a0,t1,(s1); CHECK(a0,0)
  amoadd.w.rl   a0,t1,(s1); CHECK(a0,1)
  amoadd.w.aqrl a0,t1,(s1); CHECK(a0,2)
  lr.w.aq a0,(s1); CHECK(a0,3)
  sc.w.rl a2,t1,(s1); CHECK(a2,0)
  lr.w.aqrl a0,(s1); CHECK(a0,1)
  li t1,9
  sc.w.aqrl a2,t1,(s1); CHECK(a2,0)
  lw a1,0(s1); CHECK(a1,9)
  // ---- 3. store buffer: buffered store to the same word is seen by the AMO read
  li t0,0x11; sw t0,8(s0)
  addi s1,s0,8
  li t1,1; amoadd.w a0,t1,(s1); CHECK(a0,0x11)
  lw a1,0(s1); CHECK(a1,0x12)
  // byte and halfword stores merge before the AMO
  li t0,0x44332211; sw t0,12(s0)
  li t0,0xaa; sb t0,13(s0)
  li t0,0xbbcc; sh t0,14(s0)
  addi s1,s0,12
  li t1,0x100; amoor.w a0,t1,(s1); CHECK(a0,0xbbccaa11)
  lw a1,0(s1); CHECK(a1,0xbbccab11)
  // different words: store D, AMO E, both visible afterwards
  addi s1,s0,20
  sw zero,0(s1)
  li t0,0x55; sw t0,16(s0)
  li t1,0x66; amoswap.w a0,t1,(s1); CHECK(a0,0)
  lw a1,16(s0); CHECK(a1,0x55)
  lw a1,0(s1); CHECK(a1,0x66)
  // back-to-back AMOs to one word, then an immediate load and a dependent use
  sw zero,24(s0)
  addi s1,s0,24
  li t1,5
  amoadd.w a0,t1,(s1)
  amoadd.w a0,t1,(s1)
  amoadd.w a0,t1,(s1)
  addi a3,a0,1; CHECK(a3,11)
  lw a1,0(s1); CHECK(a1,15)
  // register overlap: rd==rs2 and rd==rs1
  li a0,2; amoadd.w a0,a0,(s1); CHECK(a0,15)
  lw a1,0(s1); CHECK(a1,17)
  mv a4,s1; li t1,3; amoswap.w a4,t1,(a4); CHECK(a4,17)
  lw a1,0(s1); CHECK(a1,3)
  // rd = x0 still updates memory
  li t1,4; amoadd.w zero,t1,(s1)
  lw a1,0(s1); CHECK(a1,7)
  // ---- 4. LR/SC rules
  addi s1,s0,28
  addi s2,s0,32
  li t0,100; sw t0,0(s1)
  li t0,200; sw t0,0(s2)
  li t1,1
  sc.w a2,t1,(s1); CHECK(a2,1)          // no reservation: fails, no write
  lw a1,0(s1); CHECK(a1,100)
  lr.w a0,(s1); CHECK(a0,100)
  addi a0,a0,1
  sc.w a2,a0,(s1); CHECK(a2,0)          // success
  sc.w a2,a0,(s1); CHECK(a2,1)          // reservation consumed by the previous SC
  lw a1,0(s1); CHECK(a1,101)
  lr.w a0,(s1)
  sc.w a2,t1,(s2); CHECK(a2,1)          // other address fails
  lw a1,0(s2); CHECK(a1,200)
  lr.w a0,(s1)
  lr.w a0,(s2)
  sc.w a2,t1,(s1); CHECK(a2,1)          // reservation moved to s2
  lr.w t2,(s2)
  sc.w t2,t2,(s2); CHECK(t2,0)          // rd == rs2: stores the LR value, then rd = 0
  lw a1,0(s2); CHECK(a1,200)
  lr.w zero,(s1)
  li t1,55
  sc.w zero,t1,(s1)                     // rd = x0 success still writes
  lw a1,0(s1); CHECK(a1,55)
  // short LR/SC increment loop
  sw zero,0(s1)
  li t3,20
lrsc_loop:
  lr.w a0,(s1)
  addi a0,a0,3
  sc.w a2,a0,(s1)
  bnez a2,lrsc_loop
  addi t3,t3,-1
  bnez t3,lrsc_loop
  lw a1,0(s1); CHECK(a1,60)
  // a trap between LR and SC drops the reservation (the kernel also clears it on trap return)
  lr.w a0,(s1)
  TRAP(11,0,lrsc_ecall)
lrsc_ecall: ecall
  sc.w a2,a0,(s1); CHECK(a2,1)
  lw a1,0(s1); CHECK(a1,60)
  // ---- 5. precise faults: rd unchanged, memory unchanged, cause/tval/epc exact
  li t0,0x77; sw t0,36(s0)
  addi s1,s0,36
  li a0,0x5a5a
  addi s3,s1,2
  TRAP(6,0x80001826,amo_misaligned)
amo_misaligned: amoadd.w a0,t1,(s3)
  CHECK(a0,0x5a5a)
  lw a1,0(s1); CHECK(a1,0x77)
  TRAP(4,0x80001826,lr_misaligned)
lr_misaligned: lr.w a0,(s3)
  CHECK(a0,0x5a5a)
  TRAP(6,0x80001826,sc_misaligned)
sc_misaligned: sc.w a0,t1,(s3)
  CHECK(a0,0x5a5a)
  li s3,0x90000000
  TRAP(7,0x90000000,amo_access)
amo_access: amoswap.w a0,t1,(s3)
  CHECK(a0,0x5a5a)
  TRAP(5,0x90000000,lr_access)
lr_access: lr.w a0,(s3)
  CHECK(a0,0x5a5a)
  // An SC without reservation to an inaccessible address: the RTL fails it without any bus
  // access (rd=1), Spike raises a store access fault. Both are legal; not compared here.
  li t0,6
  bne s7,t0,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
1:j 1b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
