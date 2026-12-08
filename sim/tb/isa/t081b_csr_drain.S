# T081-A2b directed test: cache-CSR decode bypass vs store-buffer drains. Each round fills the 4-entry store buffer
# with cached write hits and immediately issues an access to the cache CSR window (0x40000100..0x4000013f) whose
# size is not a word, so the frontend must answer it with an error only after the buffer drained: lh -> load access
# fault (cause 5), sb -> store access fault (cause 7). The handler checks cause and mepc; data stored before the
# fault must be visible afterwards, and the faulting store must not have changed memory or CSR state.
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
  bne t5,s9,fail
  csrr t5,mepc
  bne t5,s10,fail
  addi t5,t5,4
  csrw mepc,t5
  addi s11,s11,1
  mret
.org 0x200
main:
  la s0,buf
  lw t0,0(s0)
  lw t0,32(s0)
  li s1,0
  li s11,0
  li s2,0x40000100
1:
  # 4 stores (fill the buffer) then a CSR halfword load: load access fault
  addi t1,s1,0x31
  sw t1,0(s0)
  sw t1,4(s0)
  sw t1,32(s0)
  sw t1,36(s0)
  li s9,5
  la s10,csr_load
csr_load:
  lh t2,2(s2)
  lw t2,36(s0)
  bne t1,t2,fail
  # 3 stores, a load hit, then a CSR byte store: store access fault
  addi t1,t1,7
  sw t1,8(s0)
  sh t1,12(s0)
  sw t1,40(s0)
  lw t3,0(s0)
  li s9,7
  la s10,csr_store
csr_store:
  sb t1,4(s2)
  lw t2,40(s0)
  bne t1,t2,fail
  # back-to-back: store, CSR fault, store, CSR fault without intervening loads
  sw s1,44(s0)
  li s9,5
  la s10,csr_load2
csr_load2:
  lb t2,8(s2)
  sw s1,48(s0)
  li s9,7
  la s10,csr_store2
csr_store2:
  sh s1,0(s2)
  lw t2,44(s0)
  bne t2,s1,fail
  lw t2,48(s0)
  bne t2,s1,fail
  addi s1,s1,1
  li t0,6
  bne s1,t0,1b
  li t0,24
  bne s11,t0,fail
  fence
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
  .word 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
