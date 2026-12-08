/* Latest unready WAW, captured WAR, repeated finite-tag reuse and fault kill. */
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
  li t6,5
  bne t5,t6,fail
  csrr t5,mtval
  li t6,0x80003000
  bne t5,t6,fail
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
  li s1,17
  sw s1,0(s0)
  li t0,1
  lw t0,0(s0)
  add t1,t0,zero
  bne t1,s1,fail
  li t0,3
  mul t0,t0,s1
  addi t1,t0,1
  li t0,99
  li t2,52
  bne t1,t2,fail
  li s5,40
reuse_loop:
  li t0,-1
  lw t0,0(s0)
  addi t1,t0,1
  sw t1,4(s0)
  lw t2,4(s0)
  li t3,18
  bne t2,t3,fail
  addi s5,s5,-1
  bnez s5,reuse_loop
  li t0,41
  li s2,0x80003000
  la s9,faulting_load
faulting_load:
  lw t0,0(s2)
  # This may have bound the faulting producer before its error became known.
  # Trap must kill it; the refetched instruction uses the surviving old RF=41.
  addi t1,t0,1
  li t2,42
  bne t1,t2,fail
  li t2,1
  bne s7,t2,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
done: j done
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
  j fail
