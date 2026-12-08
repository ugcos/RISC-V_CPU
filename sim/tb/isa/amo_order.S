// aq/rl ordering stimulus for tb/linux/tb_amo_order.sv (checks are in the TB, on the backend
// access order). Every word is touched once (except the AMO's own read+write) and every RAM
// target sits in its own cold 32-byte line, so its first access is visible at the backend.
//   X1 0x1000 X2 0x1040 X3 0x1080 | Y1 0x1100 Y2 0x1140 Y3 0x1180 | Z1 0x1200 Z2 0x1240 (RAM)
//   D1 0x90000000 D2 0x90000004 D3 0x90000008 (device model, blocking like the SoC AXI path)
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
_start:
  la t0,fail
  csrw mtvec,t0
  li s0,0x80001000
  li s1,0x90000000
  li t1,1
  li t2,0x55
  // 1. rl: RAM store X1, then AMO.rl on RAM word Y1
  sw t2,0(s0)
  addi a0,s0,0x100
  amoadd.w.rl a1,t1,(a0)
  // 2. rl: RAM store X2, then AMO.rl on device word D1
  sw t2,0x40(s0)
  amoswap.w.rl a1,t1,(s1)
  // 3. rl: device store D2, then AMO.rl on RAM word Y2
  sw t2,4(s1)
  addi a0,s0,0x140
  amoor.w.rl a1,t1,(a0)
  // 4. aq: AMO.aq on device word D3, then load RAM word Z1
  addi a2,s1,8
  amoadd.w.aq a1,t1,(a2)
  lw a3,0x200(s0)
  // 5. aq: AMO.aq on RAM word Y3, then load RAM word Z2
  addi a0,s0,0x180
  amoadd.w.aqrl a1,t1,(a0)
  lw a3,0x240(s0)
  // 7. rl with a full store buffer: four RAM stores X4..X7, then AMO.rl on RAM word Y4
  li s2,0x80001300
  sw t2,0(s2)
  sw t2,0x40(s2)
  sw t2,0x80(s2)
  sw t2,0xc0(s2)
  addi a0,s0,0x1c0
  amoadd.w.rl a1,t1,(a0)
  // 8. aqrl with a full store buffer: four stores, then AMO.aqrl on 0x1600
  li s2,0x80001500
  sw t2,0(s2)
  sw t2,0x40(s2)
  sw t2,0x80(s2)
  sw t2,0xc0(s2)
  addi a0,s0,0x600
  amoadd.w.aqrl a1,t1,(a0)
  // 9. SC.rl after three stores (reservation taken first on 0x1640)
  addi a0,s0,0x640
  lr.w a1,(a0)
  li s2,0x80001700
  sw t2,0(s2)
  sw t2,0x40(s2)
  sw t2,0x80(s2)
  sc.w.rl a3,t1,(a0)
  bnez a3,fail
  // 10. LR.aqrl after three stores: its read must follow them
  li s2,0x80001800
  sw t2,0(s2)
  sw t2,0x40(s2)
  sw t2,0x80(s2)
  addi a0,s2,0xc0
  lr.w.aqrl a1,(a0)
  // 11. control: plain AMO (no rl) after four stores may still overtake (unchanged)
  li s2,0x80001900
  sw t2,0(s2)
  sw t2,0x40(s2)
  sw t2,0x80(s2)
  sw t2,0xc0(s2)
  addi a0,s2,0x100
  amoadd.w a1,t1,(a0)
  // 12. FENCE (FenceDrainOnly): four RAM stores fill the store buffer, FENCE rw,rw, then a load of another
  //     cold word: the load must reach the backend after every buffered store
  li s2, 0x80001b00
  sw t2, 0(s2)
  sw t2, 0x40(s2)
  sw t2, 0x80(s2)
  sw t2, 0xc0(s2)
  fence rw, rw
  lw a3, 0x100(s2)
  // 6. same word: store X3, then AMO on X3 must read the stored value
  addi a0,s0,0x80
  sw t2,0(a0)
  amoadd.w a1,t1,(a0)
  li t3,0x55
  bne a1,t3,fail
  fence.i
  li t0,0x80001ff0
  sw t1,0(t0)
1:j 1b
.balign 256
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
