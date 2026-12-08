# T079 directed test: conditional branches whose operand is a returning load (deferred MEM resolution).
# Taken/not-taken, both mispredict directions, L0 branch + L1 fallthrough prune, L0 ALU + L1 branch,
# load misses, back-to-back load->branch, young load/store/mul/div after the branch, wrong-path stores
# to a sentinel, and a load-dependent taken branch to a misaligned target (instruction-misaligned trap).
.option norvc
.section .text.init
.globl _start
.globl tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
.set PATTERN_ONES,25
.set FIRST40_ONES,21
.set FIRST40_ZERO_NEXT_ONE,11
.set COLD_GE48,4
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
trap_entry:
  csrr t5,mcause
  bnez t5,fail
  csrr t5,mepc
  la t6,misaligned_branch
  bne t5,t6,fail
  csrr t5,mtval
  addi t6,t6,2
  bne t5,t6,fail
  csrr t5,mepc
  addi t5,t5,8
  csrw mepc,t5
  addi s11,s11,1
  mret
.org 0x200
main:
  li sp,0x80001fc0
  li s11,0
  # 1) L0 load-dependent branch with an L1 fallthrough ALU (pruned whenever taken).
  la s0,pattern
  li s1,0
  li s2,0
  li s3,48
1:
  lw t0,0(s0)
  .balign 8
  beqz t0,2f
  addi s2,s2,1
2:
  addi s0,s0,4
  addi s1,s1,1
  bne s1,s3,1b
  li t1,PATTERN_ONES
  bne s2,t1,fail
  # 2) L0 ALU + L1 load-dependent branch.
  la s0,pattern
  li s1,0
  li s2,0
  li s4,0
3:
  lw t0,0(s0)
  .balign 8
  addi s4,s4,1
  bnez t0,4f
  addi s2,s2,1
4:
  addi s0,s0,4
  addi s1,s1,1
  bne s1,s3,3b
  li t1,48-PATTERN_ONES
  bne s2,t1,fail
  bne s4,s3,fail
  # 3) Back-to-back load->branch chains with young load/store/mul/div on both paths;
  #    the taken path stores to the sentinel, the fallthrough path must not.
  la s0,pattern
  la s5,sentinel
  sw zero,0(s5)
  li s1,0
  li s2,0
  li s6,0
5:
  lw t0,0(s0)
  bnez t0,6f
  lw t1,4(s0)
  beqz t1,7f
  lw t2,8(s0)
  sw t2,4(s5)
  mul t3,t2,s3
  div t4,t3,s3
  bne t4,t2,fail
  addi s6,s6,1
  j 7f
6:
  lw t2,0(s5)
  addi t2,t2,1
  sw t2,0(s5)
  mul t3,t2,t2
  addi s2,s2,1
7:
  addi s0,s0,4
  addi s1,s1,1
  li t1,40
  bne s1,t1,5b
  lw t2,0(s5)
  bne t2,s2,fail
  li t1,FIRST40_ONES
  bne s2,t1,fail
  li t1,FIRST40_ZERO_NEXT_ONE
  bne s6,t1,fail
  # 4) Cold misses: each branch consumes the first word of a never-touched line.
  la s0,cold
  li s1,0
  li s2,0
8:
  lw t0,0(s0)
  bltu t0,s3,9f
  addi s2,s2,1
9:
  addi s0,s0,32
  addi s1,s1,1
  li t1,8
  bne s1,t1,8b
  li t1,COLD_GE48
  bne s2,t1,fail
  # 5) Signed/unsigned compares against a loaded value (blt/bge/bltu/bgeu/bne).
  la s0,signed_vals
  lw t0,0(s0)
  blt t0,zero,10f
  j fail
10:
  lw t0,4(s0)
  bge t0,zero,11f
  j fail
11:
  lw t0,0(s0)
  bgeu t0,s3,12f
  j fail
12:
  lw t0,4(s0)
  bne t0,s3,fail
  # 7) M directly behind a load-dependent branch (both paths; wrong-path M must never start).
  la s0,pattern
  li s1,0
  li s2,0
  li s6,0
15:
  lw t0,0(s0)
  bnez t0,16f
  mul t3,s3,s3
  add s6,s6,t3
  j 17f
16:
  div t3,s3,s3
  add s2,s2,t3
17:
  addi s0,s0,4
  addi s1,s1,1
  bne s1,s3,15b
  li t1,PATTERN_ONES
  bne s2,t1,fail
  li t1,(48-PATTERN_ONES)*48*48
  bne s6,t1,fail
  # 6) Load-dependent taken branch to a misaligned target: precise trap from the deferred branch.
  la s0,pattern_one
  lw t0,0(s0)
  .balign 8
misaligned_branch:
  bnez t0,misaligned_branch+2
  addi s11,s11,16
  li t1,1
  bne s11,t1,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
13:j 13b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
14:j 14b
.balign 64
pattern:
  .word 1,0,0,1,1,1,0,1, 0,0,0,1,0,1,1,0, 1,1,1,1,0,0,0,0, 1,0,1,0,1,0,1,0, 0,1,1,0,0,1,1,1, 1,0,0,0,1,1,0,1
  .word 0,0,0,0
pattern_one:
  .word 1
signed_vals:
  .word -5,48
.balign 64
cold:
  .word 50,0,0,0,0,0,0,0, 3,0,0,0,0,0,0,0, 48,0,0,0,0,0,0,0, 47,0,0,0,0,0,0,0
  .word 1000,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 49,0,0,0,0,0,0,0, 2,0,0,0,0,0,0,0
.balign 16
sentinel:
  .word 0,0
