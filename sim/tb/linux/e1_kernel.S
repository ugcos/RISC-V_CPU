// Linux E1 stand-in kernel for the rvmon loader simulation (loaded by the host script at 0xC000_0000).
// Checks the Linux RISC-V boot hand-off: a0 = 0, a1 = DTB address with big-endian magic d00dfeed,
// mcounteren = 7, MIE = 0; prints "KERNEL a0=.. a1=.. mcounteren=.. magic=.." then "KERNEL OK" (tohost = 1)
// or "KERNEL BAD" (tohost = 3). Uses the UART as rvmon left it. Padded so the image spans three 1 KiB blocks.
.option norvc
.option norelax
.globl _start
.equ UART, 0x40002000
.section .ddr, "ax"
_start:
  mv s0, a0
  mv s1, a1
  csrr s2, mcounteren
  csrr s4, mstatus
  lbu t0, 0(s1)
  lbu t1, 1(s1)
  lbu t2, 2(s1)
  lbu t3, 3(s1)
  slli t0, t0, 24
  slli t1, t1, 16
  slli t2, t2, 8
  or s3, t0, t1
  or s3, s3, t2
  or s3, s3, t3
  la a0, m_k
  call puts
  mv a0, s0
  call puthex
  la a0, m_a1
  call puts
  mv a0, s1
  call puthex
  la a0, m_mc
  call puts
  mv a0, s2
  call puthex
  la a0, m_mg
  call puts
  mv a0, s3
  call puthex
  li a0, 10
  call putc
  bnez s0, bad
  li t0, 7
  bne s2, t0, bad
  andi t0, s4, 8
  bnez t0, bad
  li t0, 0xd00dfeed
  bne s3, t0, bad
  la a0, m_ok
  call puts
  li t0, 1
  j done
bad:
  la a0, m_bad
  call puts
  li t0, 3
done:
  li t1, 0x80001ff0
  sw t0, 0(t1)
1:j 1b
putc:
  li t0, UART
1:lw t1, 20(t0)
  andi t1, t1, 0x20
  beqz t1, 1b
  sw a0, 0(t0)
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
puthex:
  mv t4, a0
  mv t5, ra
  li t6, 28
1:srl a0, t4, t6
  andi a0, a0, 15
  addi a0, a0, 48
  li t0, 57
  ble a0, t0, 2f
  addi a0, a0, 39
2:call putc
  addi t6, t6, -4
  bgez t6, 1b
  mv ra, t5
  ret
m_k:   .asciz "KERNEL a0="
m_a1:  .asciz " a1="
m_mc:  .asciz " mcounteren="
m_mg:  .asciz " magic="
m_ok:  .asciz "KERNEL OK\n"
m_bad: .asciz "KERNEL BAD\n"
.org 2500
