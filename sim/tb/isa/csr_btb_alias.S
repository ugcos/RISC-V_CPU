# CSR / SYSTEM instruction aliasing a taken BTB entry (Linux MMU board crash, 2026-10-28, docs/linux/MMU_TRACE.md).
# run_cpu.py --atomic --privu --privs --mmu --vm --iss (1 MiB TB RAM), production BtbTagBits=12.
# fa/fb at 0x8000_06xx/07xx hold always-taken branches; their slots are copied-to code at +0x8_0000 (only pc bit 19
# differs: outside the 12-bit partial tag for 16 and 32 BTB entries, so the BTB entry is shared). There, the branch
# slot holds a CSR write (fe) and a FENCE (ff). Fetch predicts them taken to fa/fb's targets; the core must still
# continue at pc+4. Wrong path: s2/s3 get an extra +1 and s4/s5 miss theirs. On the board the CSR was
# `csrs sstatus` at 0xC01501E0 aliasing `beq` at 0xC00501E0 (64 entries, tag pc[19:8]).
.option norvc
.section .text.init
.globl _start
.globl tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
.set ALIAS,0x80000
_start:
  la t0,fail
  csrw mtvec,t0
  j main
.org 0x200
main:
  li sp,0x80001fc0
  // copy the templates into the aliasing addresses, then make them visible to fetch
  la a0,tpl_e
  li a1,0x80000600+ALIAS
  li a2,4
  call copy
  la a0,tpl_f
  li a1,0x80000700+ALIAS
  li a2,4
  call copy
  fence.i
  li s0,0
  li s1,48
  li s2,0
  li s3,0
  li s4,0
  li s5,0
  li s8,0x80000600+ALIAS
  li s9,0x80000700+ALIAS
1:
  call fa
  call fb
  jalr s8
  jalr s9
  addi s0,s0,1
  bne s0,s1,1b
  bne s2,s1,fail
  bne s3,s1,fail
  bne s4,s1,fail
  bne s5,s1,fail
  csrr t0,mscratch
  addi t1,s1,-1
  bne t0,t1,fail
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
2:j 2b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
3:j 3b
copy:                     // a2 words from a0 to a1
  lw t0,0(a0)
  sw t0,0(a1)
  addi a0,a0,4
  addi a1,a1,4
  addi a2,a2,-1
  bnez a2,copy
  ret
.org 0x600
fa:
  addi t0,zero,1
  beq zero,zero,4f
  addi s2,s2,100
4:
  addi s2,s2,1
  ret
.org 0x700
fb:
  addi t0,zero,1
  beq zero,zero,5f
  addi s3,s3,100
5:
  addi s3,s3,1
  ret
.org 0x800
tpl_e:                    // runs at 0x8008_0600: the CSR sits in fa's branch slot (+4)
  addi t0,zero,1
  csrw mscratch,s0
  addi s4,s4,1
  ret
tpl_f:                    // runs at 0x8008_0700: the FENCE sits in fb's branch slot (+4)
  addi t0,zero,1
  fence
  addi s5,s5,1
  ret
