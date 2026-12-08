.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
_start:
  la t0,trap_entry
  csrw mtvec,t0
  j main
.org 0x100
trap_entry:
  csrr t5,mcause
  bne t5,s10,fail
  csrr t5,mtval
  bne t5,s11,fail
  csrr t5,mepc
  bne t5,s9,fail
  beqz s8,normal_return
  mv t5,s8
  li s8,0
  j restore
normal_return:
  addi t5,t5,4
restore:
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  li s8,0
  li s0,0x80001800
  li t0,0x12345678
  sw t0,0(s0)
  li s10,4
  li s11,0x80001801
  la s9,bad_load
bad_load: lw zero,1(s0)
  li s10,6
  li s11,0x80001801
  la s9,bad_store
bad_store: sw t0,1(s0)
  lw t1,0(s0)
  bne t0,t1,fail
  li s10,5
  li s11,0x90000000
  la s9,load_error
  mv t2,s11
load_error: lw zero,0(t2)
  li s10,7
  la s9,store_error
store_error: sw t0,0(t2)
  li s10,2
  li s11,1
  la s9,illegal_short
illegal_short: .word 0xabcd0001
  li s11,0xabcd0000
  la s9,illegal_zero_prefix
illegal_zero_prefix: .word 0xabcd0000
  li s11,-1
  la s9,illegal_ones
illegal_ones: .word 0xffffffff
  li s10,0
  la t2,bad_target
  addi t2,t2,2
  mv s11,t2
  la s9,bad_target
bad_target: jalr zero,0(t2)
  li s10,1
  li s11,0x90000000
  mv s9,s11
  la s8,after_i_error
  jalr zero,0(s11)
after_i_error:
  li s10,3
  li s11,0
  la s9,breakpoint
breakpoint: ebreak
  li t0,10
  bne s7,t0,fail
  // Real I/D code visibility: overwrite a previously fetched instruction.
  jal ra,patch_target
  li t1,1
  bne a0,t1,fail
  la t0,patch_target
  li t1,0x00900513
  sw t1,0(t0)
  fence.i
  jal ra,patch_target
  li t1,9
  bne a0,t1,fail
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
1:j 1b
patch_target:
  li a0,1
  ret
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
