# T081-A2 directed test: posted store-buffer drains (PostedWriteHit). Store->load to the same word, partial bytes
# and halfwords, store followed by a load miss on a cold line, bursts that fill the 4-entry store buffer, loads that
# hit while a posted ack is pending, FENCE and FENCE.I after stores, and an uncached load outside RAM (0x80002000)
# right after a store: it must be ordered behind the pending ack and return a precise load access fault (cause 5).
.option norvc
.section .text.init
.globl _start
.globl tohost,fromhost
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
  csrr t5,mepc
  la t6,uncached_load
  bne t5,t6,fail
  addi t5,t5,4
  csrw mepc,t5
  addi s11,s11,1
  mret
.org 0x200
main:
  la s0,buf
  # warm the lines of buf so stores are cached write hits
  lw t0,0(s0)
  lw t0,32(s0)
  lw t0,64(s0)
  li s1,0
  li s11,0
1:
  # 1) same word store -> load
  addi t1,s1,0x123
  sw t1,0(s0)
  lw t2,0(s0)
  bne t1,t2,fail
  # 2) partial bytes / halfwords then word and byte reads
  li t1,0x11223344
  sw t1,4(s0)
  li t3,0xaa
  sb t3,5(s0)
  lw t2,4(s0)
  li t4,0x1122aa44
  bne t2,t4,fail
  li t3,0xbeef
  sh t3,6(s0)
  lbu t2,7(s0)
  li t4,0xbe
  bne t2,t4,fail
  lhu t2,4(s0)
  li t4,0xaa44
  bne t2,t4,fail
  # 3) burst of 6 stores (fills the store buffer) with interleaved independent hits
  sw s1,32(s0)
  sw s1,36(s0)
  lw t2,64(s0)
  sw s1,40(s0)
  sw s1,44(s0)
  sw s1,48(s0)
  sw s1,52(s0)
  lw t2,52(s0)
  bne t2,s1,fail
  lw t2,32(s0)
  bne t2,s1,fail
  # 4) store then load miss on a line never touched before (cold, other set)
  slli t5,s1,6
  la t6,cold
  add t6,t6,t5
  sw s1,8(s0)
  lw t2,0(t6)
  bnez t2,fail
  lw t2,8(s0)
  bne t2,s1,fail
  # 5) uncached access right after a store: ordered behind the posted ack, faults precisely
  sw s1,12(s0)
  li t6,0x80002000
uncached_load:
  lw t2,0(t6)
  lw t2,12(s0)
  bne t2,s1,fail
  # 6) FENCE / FENCE.I after stores
  sw s1,16(s0)
  fence
  lw t2,16(s0)
  bne t2,s1,fail
  sw s1,20(s0)
  fence.i
  lw t2,20(s0)
  bne t2,s1,fail
  addi s1,s1,1
  li t0,8
  bne s1,t0,1b
  li t0,8
  bne s11,t0,fail
  # final memory image check through a different access width
  lw t2,4(s0)
  li t4,0xbeefaa44
  bne t2,t4,fail
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
2:j 2b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
3:j 3b
.balign 64
buf:
  .word 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
.balign 64
cold:
  .space 512
