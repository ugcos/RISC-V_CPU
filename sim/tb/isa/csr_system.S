/* Frozen Machine 1.12: literal expectations; clocks are read only inhibited. */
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
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x200
main:
  li s7,0
  csrr t0,misa
  li t1,0x40001100
  bne t0,t1,fail
  li t0,5
  csrw mcountinhibit,t0
  li t0,0xfffffff0
  csrw mcycle,t0
  csrw minstret,t0
  li t1,0x12345
  csrw mcycleh,t1
  csrw minstreth,t1
  csrr t2,cycle
  bne t2,t0,fail
  csrr t2,instret
  bne t2,t0,fail
  csrr t2,cycleh
  bne t2,t1,fail
  csrr t2,instreth
  bne t2,t1,fail
  li t0,0x1200
  csrrw t1,mscratch,t0
  bnez t1,fail
  csrrsi t1,mscratch,3
  bne t1,t0,fail
  li t0,0x1203
  csrrci t1,mscratch,1
  bne t1,t0,fail
  csrrs t1,mscratch,zero
  li t0,0x1202
  bne t1,t0,fail
  csrrc t1,mscratch,zero
  bne t1,t0,fail
  csrrwi zero,mscratch,0
  csrr t1,mscratch
  bnez t1,fail
  # Zero-valued NON-x0 source still expresses a forbidden RO write.
  li t0,0
  li s10,2
  li s11,0xc002a073
  la s9,readonly_zero_source
readonly_zero_source: csrrs zero,cycle,t0
  li s10,11
  li s11,0
  la s9,ecall_case
ecall_case: ecall
  li t0,2
  bne s7,t0,fail
  # Restart only IR; 32 ADDIs, one LI and the inhibiting CSRW retire.
  # The CSR which enables IR sees the old inhibited state.
  li t0,-16
  csrw minstret,t0
  li t1,0x12345
  csrw minstreth,t1
  li t0,1
  csrw mcountinhibit,t0
  .rept 16
    addi s0,zero,7
    addi s1,zero,11
  .endr
  li t0,5
  csrw mcountinhibit,t0
  csrr t2,instret
  li t3,18
  bne t2,t3,fail
  csrr t2,instreth
  li t3,0x12346
  bne t2,t3,fail
  # CY remained inhibited throughout, including traps and partial retirement.
  csrr t2,cycle
  li t3,-16
  bne t2,t3,fail
  csrr t2,cycleh
  li t3,0x12345
  bne t2,t3,fail
  wfi
  fence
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
