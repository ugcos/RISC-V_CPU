// Linux D1 SoC directed test (local RAM firmware, tb/linux/tb_soc_linux.sv). UART divisor 1 (ClockHz/16).
//  1 UART init + banner        2 soc_ctrl ID / DDR size / DDR ready      3 DDR word/half/byte, spread addresses
//  4 copy a routine into DDR, FENCE.I, execute it                       5 CLINT mtime runs, timer interrupt
//  6 CLINT software interrupt  7 UART RX: echo bytes until '\n', expect "ping"   8 "D1 PASS", tohost = 1
// Any failure prints "D1 FAIL <n>" and writes tohost = 3.
.option norvc
.option norelax
.globl _start, tohost, fromhost
.set tohost, 0x80001ff0
.set fromhost, 0x80001ff8
.equ UART, 0x40002000
.equ CLINT, 0x40010000
.equ CTRL, 0x4000b000
.equ DDR, 0xC0000000
.section .text.init, "ax"
_start:
  li sp, 0x80001f00
  la t0, trap
  csrw mtvec, t0
  li s9, 0                       // interrupt flags: bit0 timer, bit1 software
  // 1. UART: 8N1, divisor 1, FIFOs on
  li s0, UART
  li t0, 0x83
  sw t0, 12(s0)
  li t0, 1
  sw t0, 0(s0)
  sw zero, 4(s0)
  li t0, 0x03
  sw t0, 12(s0)
  li t0, 0x07
  sw t0, 8(s0)
  la a0, msg_start
  call puts
  // 2. soc_ctrl
  li s1, CTRL
  li s8, 2
  lw t0, 0(s1)
  li t1, 0x534f4231
  bne t0, t1, fail
  lw t0, 0x14(s1)                // DDR window bytes (TB: 32 MiB)
  li t1, 0x02000000
  bne t0, t1, fail
  // 3. DDR: words at spread addresses, then sub-word writes
  li s8, 3
  li s2, DDR
  li t2, 0
  li t3, 0x01fffffc              // last word of the 32 MiB window
1:li t4, 0x9E3779B1
  mul t4, t4, t2
  add t5, s2, t2
  sw t4, 0(t5)
  slli t2, t2, 1
  addi t2, t2, 4
  bltu t2, t3, 1b
  add t5, s2, t3
  li t4, 0x12345678
  sw t4, 0(t5)
  li t2, 0
1:li t4, 0x9E3779B1
  mul t4, t4, t2
  add t5, s2, t2
  lw t6, 0(t5)
  bne t6, t4, fail
  slli t2, t2, 1
  addi t2, t2, 4
  bltu t2, t3, 1b
  add t5, s2, t3
  lw t6, 0(t5)
  li t4, 0x12345678
  bne t6, t4, fail
  li t5, DDR + 0x100
  li t4, 0xAABBCCDD
  sw t4, 0(t5)
  li t4, 0x11
  sb t4, 1(t5)
  li t4, 0x2233
  sh t4, 2(t5)
  lw t6, 0(t5)
  li t4, 0x223311DD
  bne t6, t4, fail
  lbu t6, 3(t5)
  li t4, 0x22
  bne t6, t4, fail
  lh t6, 2(t5)
  li t4, 0x2233
  bne t6, t4, fail
  // 4. run code from DDR
  li s8, 4
  la t0, ddr_code
  la t1, ddr_code_end
  li t2, DDR + 0x1000
1:lw t3, 0(t0)
  sw t3, 0(t2)
  addi t0, t0, 4
  addi t2, t2, 4
  bltu t0, t1, 1b
  fence.i
  li a0, 5
  li t2, DDR + 0x1000
  jalr ra, 0(t2)
  li t0, 0x2A
  bne a0, t0, fail
  // 5. CLINT: mtime advances; timer interrupt
  li s8, 5
  li s3, CLINT
  li t0, 0xBFF8
  add t0, s3, t0
  lw t1, 0(t0)
  nop
  nop
  nop
  lw t2, 0(t0)
  beq t1, t2, fail
  li t3, 0x4000
  add t3, s3, t3
  li t4, -1
  sw t4, 4(t3)                   // mtimecmp high = -1 first (no early interrupt)
  addi t5, t2, 300
  sw t5, 0(t3)
  sw zero, 4(t3)
  li t0, 0x80
  csrs mie, t0                   // MTIE
  csrsi mstatus, 8               // MIE
  li t6, 200000
1:andi t0, s9, 1
  bnez t0, 2f
  addi t6, t6, -1
  bnez t6, 1b
  j fail
2:// 6. software interrupt
  li s8, 6
  li t0, 0x08
  csrs mie, t0                   // MSIE
  li t0, 1
  sw t0, 0(s3)                   // msip = 1
  li t6, 20000
1:andi t0, s9, 2
  bnez t0, 2f
  addi t6, t6, -1
  bnez t6, 1b
  j fail
2:csrci mstatus, 8
  // 7. UART RX echo
  li s8, 7
  la a0, msg_rx
  call puts
  li s4, 0x80001c00              // RX buffer (word aligned; .balign is not honoured in this code section)
  mv s5, s4
1:lw t0, 20(s0)                  // LSR
  andi t0, t0, 1
  beqz t0, 1b
  lw a0, 0(s0)
  call putc
  li t0, 10
  beq a0, t0, 2f
  sb a0, 0(s5)
  addi s5, s5, 1
  j 1b
2:sub a0, s5, s4
  call puthex
  lw a0, 0(s4)
  call puthex
  sub t0, s5, s4
  li t1, 4
  bne t0, t1, fail
  lw t0, 0(s4)
  li t1, 0x676e6970              // "ping"
  bne t0, t1, fail
  // 8. done
  la a0, msg_pass
  call puts
  li t0, 1
  li t1, tohost
  sw t0, 0(t1)
3:j 3b

trap_fail:                       // print mcause, mepc, mtval, then fail
  csrr a0, mcause
  call puthex
  csrr a0, mepc
  call puthex
  csrr a0, mtval
  call puthex
fail:
  la a0, msg_fail
  call puts
  addi a0, s8, '0'
  call putc
  li a0, 10
  call putc
  li t0, 3
  li t1, tohost
  sw t0, 0(t1)
4:j 4b

putc:                            // a0 = byte; waits for THR empty
  li t0, UART
1:lw t1, 20(t0)
  andi t1, t1, 0x20
  beqz t1, 1b
  sw a0, 0(t0)
  ret
puthex:                          // a0 printed as 8 hex digits and a newline
  mv t4, a0
  mv t5, ra
  li t6, 28
1:srl a0, t4, t6
  andi a0, a0, 15
  addi a0, a0, '0'
  li t0, '9'
  ble a0, t0, 2f
  addi a0, a0, 39
2:call putc
  addi t6, t6, -4
  bgez t6, 1b
  li a0, 10
  call putc
  mv ra, t5
  ret
puts:
  mv t2, a0
  mv t3, ra
1:lbu a0, 0(t2)
  beqz a0, 2f
  call putc
  addi t2, t2, 1
  j 1b
2:mv ra, t3
  ret

.balign 64
trap:
  addi sp, sp, -16
  sw t0, 0(sp)
  sw t1, 4(sp)
  csrr t0, mcause
  li t1, 0x80000007
  bne t0, t1, 1f
  li t0, CLINT + 0x4000          // mtimecmp = all ones: clear MTIP
  li t1, -1
  sw t1, 4(t0)
  sw t1, 0(t0)
  ori s9, s9, 1
  j 9f
1:li t1, 0x80000003
  bne t0, t1, 2f
  li t0, CLINT
  sw zero, 0(t0)                 // msip = 0
  ori s9, s9, 2
  j 9f
2:la t0, trap_fail               // unexpected trap
  csrw mepc, t0
  csrci mstatus, 8
9:lw t0, 0(sp)
  lw t1, 4(sp)
  addi sp, sp, 16
  mret

ddr_code:                        // a0 = a0 * 8 + 2
  slli a0, a0, 3
  addi a0, a0, 2
  ret
ddr_code_end:

msg_start: .asciz "D1 START\n"
msg_rx:    .asciz "RX?\n"
msg_pass:  .asciz "D1 PASS\n"
msg_fail:  .asciz "D1 FAIL "
