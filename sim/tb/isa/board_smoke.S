/* Independent local-board functional expectation, not benchmark firmware. */
.option norvc
.section .text.init
.globl _start
_start:
  la t0,trap
  csrw mtvec,t0
  j main
.org 0x100
trap:
  li t0,0x80007ff0
  li t1,3
  sw t1,0(t0)
  j trap
.org 0x200
main:
  li t0,0x80007000
  li t1,0x12345678
  sw t1,0(t0)
  lw t2,0(t0)
  bne t1,t2,trap
  li t0,0x80007fe0
  li t1,86
  sb t1,0(t0)
  li t1,50
  sb t1,0(t0)
  li t1,10
  sb t1,0(t0)
  fence.i
  li t0,0x80007ff0
  li t1,1
  sw t1,0(t0)
stop: j stop
