// Sv32 directed test (run_cpu.py --atomic --privu --privs --mmu --iss --traps 18, 64 KiB TB RAM). Compared commit
// by commit against Spike --priv=msu (Sv32, Svade). Page tables are built at run time:
//   root 0x80004000: [0x200] megapage VA 0x80000000 -> PA 0x80000000 RWX A D (S code, identity)
//                    [0x100] -> L0 table 0x80005000           (VA 0x40000000..0x403fffff)
//                    [0x101] megapage with PPN[9:0]!=0         (misaligned superpage: page fault)
//                    [0x102] -> table at PA 0x90000000         (outside RAM: access fault, no bus read)
//   L0  0x80005000:  0 -> 0x80008000 RW A D     1 -> 0x80009000 R A        2 -> 0x8000a000 RW A (D=0)
//                    3 -> 0x8000b000 RW (A=0)   4 invalid                  5 -> 0x8000c000 RW A D U
//                    6 -> 0x8000d000 X A (exec-only)  7 W without R (reserved)
//                    8 -> 0x80000000 X A (S code, exec-only alias)  9 non-leaf pointer at the last level
//                    10 -> 0x80001000 RX A U (U code)
// Every trap goes to M, which checks cause/tval/epc and returns to epc+4, or to ra when s8=1 (fetch faults).
.option norvc
.section .text.init
.globl _start,tohost,fromhost
.set tohost,0x80001ff0
.set fromhost,0x80001ff8
#define CHECK(reg,val) li t6,val; bne reg,t6,fail
#define TRAP(cause,tval,label) li s10,cause; li s11,tval; la s9,label; li s8,0
#define PTE(ppn_addr,bits) li t0,(((ppn_addr)>>12)<<10)|(bits)
#define V 1
#define R 2
#define W 4
#define X 8
#define U 16
#define A 64
#define D 128
_start:
  la t0,m_trap
  csrw mtvec,t0
  j main
.org 0x100
m_trap:
  csrr t5,mcause
  li t4,8
  beq t5,t4,4f              // ECALL from U: back to S at epc+4
  li t4,9
  beq t5,t4,5f              // ECALL from S: back to M at epc+4
  bne t5,s10,fail
  csrr t5,mtval
  bne t5,s11,fail
  csrr t5,mepc
  bne t5,s9,fail
  addi s7,s7,1
  bnez s8,3f
  csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  mret
3:csrw mepc,ra              // fetch fault: resume at the caller
  li s8,0
  mret
4:li t4,0x1800              // U ECALL: return to S at s_back
  csrc mstatus,t4
  li t4,0x0800
  csrs mstatus,t4
  la t5,s_back
  csrw mepc,t5
  addi s7,s7,1
  mret
5:li t4,0x1800              // S ECALL: return to M
  csrs mstatus,t4
6:csrr t5,mepc
  addi t5,t5,4
  csrw mepc,t5
  addi s7,s7,1
  mret
.org 0x300
main:
  li s7,0
  // ---- page tables
  li s0,0x80004000          // root
  li s1,0x80005000          // L0
  PTE(0x80000000,V|R|W|X|A|D)
  addi t3,s0,0x7fc
  sw t0,4(t3)               // [0x200]
  PTE(0x80005000,V)
  sw t0,0x400(s0)           // [0x100]
  PTE(0x80001000,V|R|W|A|D) // megapage whose PPN[9:0] = 1
  sw t0,0x404(s0)           // [0x101]
  PTE(0x90000000,V)
  sw t0,0x408(s0)           // [0x102]
  PTE(0x80008000,V|R|W|A|D)
  sw t0,0(s1)
  PTE(0x80009000,V|R|A)
  sw t0,4(s1)
  PTE(0x8000a000,V|R|W|A)
  sw t0,8(s1)
  PTE(0x8000b000,V|R|W)
  sw t0,12(s1)
  sw zero,16(s1)
  PTE(0x8000c000,V|R|W|A|D|U)
  sw t0,20(s1)
  PTE(0x8000d000,V|X|A)
  sw t0,24(s1)
  PTE(0x80009000,V|W|A|D)
  sw t0,28(s1)
  PTE(0x80000000,V|X|A)
  sw t0,32(s1)
  PTE(0x80006000,V)
  sw t0,36(s1)
  PTE(0x80001000,V|R|X|A|U)
  sw t0,40(s1)
  // data: page1 holds 0x1111, page6 (exec-only) holds 0x6666, page5 (U) holds 0x5555
  li t0,0x80009000
  li t1,0x1111
  sw t1,0(t0)
  li t0,0x8000d000
  li t1,0x6666
  sw t1,0(t0)
  li t0,0x8000c000
  li t1,0x5555
  sw t1,0(t0)
  // ---- satp = Sv32, root 0x80004000; enter S
  li t0,0x80080004
  csrw satp,t0
  sfence.vma
  li t0,0x1800
  csrc mstatus,t0
  li t0,0x0800
  csrs mstatus,t0
  la t0,super
  csrw mepc,t0
  mret
super:
  li s2,0x40000000
  // 1. RW page through translation
  li t1,0x1234
  sw t1,0(s2)
  lw t2,0(s2)
  CHECK(t2,0x1234)
  // 2. read-only page: load ok, store and AMO fault (15)
  li s3,0x40001000
  lw t2,0(s3)
  CHECK(t2,0x1111)
  TRAP(15,0x40001000,st_ro)
st_ro: sw t1,0(s3)
  TRAP(15,0x40001000,amo_ro)
amo_ro: amoadd.w t2,t1,(s3)
  lr.w t2,(s3)
  TRAP(15,0x40001000,sc_ro)
sc_ro: sc.w t2,t1,(s3)
  // 3. D=0: load ok, store faults
  li s3,0x40002000
  lw t2,0(s3)
  TRAP(15,0x40002004,st_d0)
st_d0: sw t1,4(s3)
  // 4. A=0, 5. invalid, 7. W without R: load faults (13)
  li s3,0x40003008
  TRAP(13,0x40003008,ld_a0)
ld_a0: lw t2,0(s3)
  li s3,0x40004000
  TRAP(13,0x40004000,ld_inv)
ld_inv: lw t2,0(s3)
  li s3,0x40007000
  TRAP(13,0x40007000,ld_wr)
ld_wr: lw t2,0(s3)
  // 6. U page from S: SUM=0 faults, SUM=1 reads
  li s3,0x40005000
  TRAP(13,0x40005000,ld_sum0)
ld_sum0: lw t2,0(s3)
  li t0,0x40000
  csrs sstatus,t0
  lw t2,0(s3)
  CHECK(t2,0x5555)
  csrc sstatus,t0
  // exec-only page: MXR=0 faults, MXR=1 reads
  li s3,0x40006000
  TRAP(13,0x40006000,ld_mxr0)
ld_mxr0: lw t2,0(s3)
  li t0,0x80000
  csrs sstatus,t0
  lw t2,0(s3)
  CHECK(t2,0x6666)
  csrc sstatus,t0
  // misaligned superpage, non-leaf at the last level: page faults; table outside RAM: access fault (5)
  li s3,0x40400010
  TRAP(13,0x40400010,ld_mis)
ld_mis: lw t2,0(s3)
  li s3,0x40009000
  TRAP(13,0x40009000,ld_nonleaf)
ld_nonleaf: lw t2,0(s3)
  li s3,0x40800000
  TRAP(5,0x40800000,ld_af)
ld_af: lw t2,0(s3)
  li s3,0x40800000
  TRAP(7,0x40800000,st_af)
st_af: sw t2,0(s3)
  // 8. fetch through the exec-only alias of the code page; fetch from a non-executable page faults (12)
  li a0,41
  li t0,0x40008e00          // s_inc (.org 0xe00) through the exec-only alias
  jalr ra,0(t0)
  CHECK(a0,42)
  li t0,0x40000000
  li s10,12
  li s11,0x40000000
  li s9,0x40000000
  li s8,1
  jalr ra,0(t0)
  // 9. SFENCE.VMA after a PTE change: page 0 now maps 0x80009000
  PTE(0x80009000,V|R|W|A|D)
  li t3,0x80005000
  sw t0,0(t3)
  sfence.vma
  lw t2,0(s2)
  CHECK(t2,0x1111)
  // 10. U code (page 10 = PA 0x80001000, U): U page readable, S page faults, then ECALL back to S
  li t0,0x100
  csrc sstatus,t0
  li t0,0x4000a000
  csrw sepc,t0
  sret
s_back:
  // 11. MPRV in M: ask M (ECALL from S), then M loads through translation with MPP=S and MPP=U
  ecall
  li t0,0x20000            // MPRV
  li t1,0x1800
  csrc mstatus,t1
  li t1,0x0800             // MPP=S
  csrs mstatus,t1
  csrs mstatus,t0
  lw t2,0(s2)              // VA 0x40000000 -> 0x80009000
  CHECK(t2,0x1111)
  li t1,0x1800
  csrc mstatus,t1          // MPP=U: S page faults
  TRAP(13,0x40000000,ld_mprv_u)
ld_mprv_u: lw t2,0(s2)
  csrc mstatus,t0          // MPRV off: M is untranslated again
  li t0,0x80009000
  lw t2,0(t0)
  CHECK(t2,0x1111)
  csrw satp,zero
  li t0,18                 // 16 checked faults + U ECALL + S ECALL
  bne s7,t0,fail
  fence.i
  li t0,0x80001ff0
  li t1,1
  sw t1,0(t0)
1:j 1b
fail:
  li t0,0x80001ff0
  li t1,3
  sw t1,0(t0)
2:j 2b
.org 0xe00
s_inc:
  addi a0,a0,1
  ret
// ---- U code: lives at PA 0x80001000, runs at VA 0x4000a000
.org 0x1000
u_code:
  li t0,0x40005000
  lw t1,0(t0)
  li t2,0x5555
  bne t1,t2,u_bad
  li t0,0x40000000
  li s10,13
  li s11,0x40000000
3:auipc s9,0
  addi s9,s9,12             // VA of u_ld (auipc, addi, li s8 precede it)
  li s8,0
u_ld: lw t1,0(t0)          // S page from U: page fault
  ecall                    // back to S
u_bad:
  j u_bad
