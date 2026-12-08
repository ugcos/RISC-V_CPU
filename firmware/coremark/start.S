.option norvc
.section .text.start
.globl _start,tohost,fromhost
.set tohost,0x80007ff0
.set fromhost,0x80007ff8
_start:
  .option push
  .option norelax
  la gp,__global_pointer$
  .option pop
  li sp,0x80007f00
  la t0,trap_entry
  csrw mtvec,t0
  la t0,__bss_start
  la t1,__bss_end
1:beq t0,t1,2f
  sw zero,0(t0)
  addi t0,t0,4
  j 1b
2:li a0,0
  li a1,0
  call main
3:j 3b
.balign 4
trap_entry:
#ifdef V2_UART_DIAGNOSTICS
  csrr s8,mcause
  csrr s9,mepc
  csrr s10,mtval
  la a0,trap_cause_text
  call trap_puts
  mv a0,s8
  call trap_hex
  la a0,trap_pc_text
  call trap_puts
  mv a0,s9
  call trap_hex
  la a0,trap_value_text
  call trap_puts
  mv a0,s10
  call trap_hex
  li t0,10
  li t1,0x80007fe0
  sb t0,0(t1)
#endif
  li t0,0x80007ff0
  li t1,3
  sw t1,0(t0)
4:j 4b

#ifdef V2_UART_DIAGNOSTICS
/* Terminal Trap diagnostics need no working stack and never return to code.
 * Store backpressure is provided by the existing age-authorized UART adapter. */
trap_puts:
  lbu t0,0(a0)
  beqz t0,trap_puts_done
  li t1,0x80007fe0
  sb t0,0(t1)
  addi a0,a0,1
  j trap_puts
trap_puts_done:
  ret
trap_hex:
  li t2,28
trap_hex_digit:
  srl t0,a0,t2
  andi t0,t0,15
  li t1,10
  bltu t0,t1,trap_hex_decimal
  addi t0,t0,87
  j trap_hex_emit
trap_hex_decimal:
  addi t0,t0,48
trap_hex_emit:
  li t1,0x80007fe0
  sb t0,0(t1)
  addi t2,t2,-4
  bgez t2,trap_hex_digit
  ret
.section .rodata
trap_cause_text: .asciz "V2_TRAP mcause="
trap_pc_text: .asciz " mepc="
trap_value_text: .asciz " mtval="
#endif
