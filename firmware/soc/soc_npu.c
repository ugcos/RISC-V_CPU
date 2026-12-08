/* AXI-B1 SoC firmware hook (specs/006-axi-soc-b1 D1 section 5, ICD sections 5-7).
 * Runs after stop_time inside portable_fini, so the CoreMark window never touches the SoC.
 * 1. NPU control through the AXI4-Lite window 0x4000_2000 (word lw/sw only, SoC_interface.md);
 * 2. completion by the NPU-done machine external interrupt (soc_ctrl pending/enable, W1C), the CPU
 *    spins on a RAM flag only, no bus polling;
 * 3. the CPU reads the nine YOLOX detection heads back from shared DDR through the uncached window
 *    0xC000_0000, computes an FNV-1a checksum per head and the three best cells (obj + best class).
 * NPU code never reads mcycle (bench_io measures the window with mcycle reads).
 * Build switches: SOC_FIRST/SOC_STOP default layer range when the host GO word is absent,
 * SOC_SUM_MASK heads included in the checksums, SOC_SELFTEST bus fault self-test (simulation only:
 * any exception sends bench_control to Error on the board).
 */
#include "coremark.h"
#pragma GCC optimize ("Os")
#define NPU(o) (*(volatile unsigned *)(0x40002000u+(o)))
#define SOC(o) (*(volatile unsigned *)(0x4000b000u+(o)))
#define DDRW(a) (*(volatile unsigned *)(0xc0000000u+(a)))
#ifndef SOC_FIRST
#define SOC_FIRST 0u
#endif
#ifndef SOC_STOP
#define SOC_STOP 138u
#endif
#ifndef SOC_SUM_MASK
#define SOC_SUM_MASK 0x1ffu
#endif
#define SOC_DESC 0x00100000u
#define SOC_SPIN_LIMIT 400000000u
/* board_pack_b7 net_pack_320/net.json head views: base, stride (=C for every head), cells, grid width;
 * order reg,obj,cls per scale. Only the 320x320 pack is supported (the 980-byte RAM budget). */
struct soc_view { unsigned base; unsigned short c, cells, w; };
static const struct soc_view soc_v320[9] = {
  {10005504u,4,1600,40},{10011904u,1,1600,40},{10013504u,80,1600,40},
  {10371904u,4,400,20},{10373504u,1,400,20},{10373952u,80,400,20},
  {10463552u,4,100,10},{10464000u,1,100,10},{10464128u,80,100,10}};
static volatile unsigned soc_irqs, soc_trap_cause, soc_traps;
unsigned soc_first, soc_stop, soc_cycles, soc_err, soc_status, soc_ok;
unsigned soc_sum[9];
struct soc_det { int score; unsigned scale, x, y, cls; int obj, clsv; };
struct soc_det soc_top3[3];

__attribute__((interrupt("machine"), aligned(4))) static void soc_trap(void) {
  unsigned c, pc;
  __asm__ volatile("csrr %0,mcause" : "=r"(c));
  if ((int)c < 0 && (c & 0x1fu) == 11u) { SOC(0x04) = 1u; soc_irqs++; return; }
  soc_trap_cause = c; soc_traps++;   /* exception: record, skip the 4-byte instruction (no RVC) */
  __asm__ volatile("csrr %0,mepc" : "=r"(pc));
  __asm__ volatile("csrw mepc,%0" ::"r"(pc + 4));
}
static unsigned soc_set_trap(void) {
  unsigned old; __asm__ volatile("csrr %0,mtvec" : "=r"(old));
  __asm__ volatile("csrw mtvec,%0" ::"r"((unsigned)&soc_trap)); return old;
}
static void soc_restore_trap(unsigned old) { __asm__ volatile("csrw mtvec,%0" ::"r"(old)); }
static unsigned soc_byte(unsigned addr) { return (DDRW(addr & ~3u) >> ((addr & 3u) * 8u)) & 0xffu; }

#ifdef SOC_SELFTEST
unsigned soc_selftest_fail;
static void soc_expect(unsigned what, unsigned got, unsigned exp) { if (got != exp) soc_selftest_fail |= 1u << what; }
static void soc_selftest(void) {
  unsigned old = soc_set_trap(), v;
  soc_expect(0, NPU(0x000), 0x56354841u);                /* NPU ID through AXI-Lite + v5_soc_bridge */
  soc_expect(1, SOC(0x00), 0x534f4231u);                 /* soc_ctrl ID */
  soc_traps = 0; NPU(0x010) = 0x1234u;                   /* read-only NPU register: store access fault */
  soc_expect(2, soc_traps * 16u + soc_trap_cause, 16u + 7u);
  soc_traps = 0; *(volatile unsigned char *)0x40002104u = 1u;   /* byte store to the NPU window */
  soc_expect(3, soc_traps * 16u + soc_trap_cause, 16u + 7u);
  soc_traps = 0; v = *(volatile unsigned *)0x4000c000u;  /* unmapped SoC page: load access fault */
  soc_expect(4, soc_traps * 16u + soc_trap_cause, 16u + 5u);
  NPU(0x104) = 0x00123440u; soc_expect(5, NPU(0x104), 0x00123440u);   /* DESC write/read back */
  DDRW(0x01f00000u) = 0x11223344u; DDRW(0x01f00004u) = 0xa5a5a5a5u;  /* shared DDR window */
  *(volatile unsigned char *)(0xc1f00001u) = 0xeeu;
  *(volatile unsigned short *)(0xc1f00006u) = 0x5a5au;
  soc_expect(6, DDRW(0x01f00000u), 0x1122ee44u);
  soc_expect(7, DDRW(0x01f00004u), 0x5a5aa5a5u);
  soc_expect(8, *(volatile unsigned char *)(0xc1f00002u), 0x22u);
  soc_traps = 0; v = *(volatile unsigned *)0xfffffffcu;   /* beyond SoC DDR_BYTES (sim 32 MiB) */
  soc_expect(9, soc_traps * 16u + soc_trap_cause, (SOC(0x14) < 0x40000000u) ? 16u + 5u : 0u);
  soc_expect(10, SOC(0x0c) & 1u, 1u);                    /* ddr_ready */
  (void)v; soc_restore_trap(old);
}
#endif

static void soc_postprocess(const struct soc_view *v) {
  for (unsigned k = 0; k < 3; k++) soc_top3[k].score = -1000;
  for (unsigned h = 0; h < 9; h++) {          /* FNV-1a over each head's packed int8 bytes */
    unsigned s = 0x811c9dc5u, n = v[h].cells * v[h].c, a = v[h].base;
    if ((SOC_SUM_MASK >> h) & 1u)
      for (unsigned i = 0; i < n; i += 4) {
        unsigned wd = DDRW(a + i);
        for (unsigned b = 0; b < 4 && i + b < n; b++) { s ^= (wd >> (8u * b)) & 0xffu; s *= 0x01000193u; }
      }
    soc_sum[h] = s;
  }
  for (unsigned sc = 0; sc < 3; sc++) {       /* three best cells by objectness, then best class */
    const struct soc_view *ob = &v[sc * 3 + 1], *cl = &v[sc * 3 + 2];
    for (unsigned p = 0; p < ob->cells; p++) {
      int obj = (signed char)soc_byte(ob->base + p);
      if (obj + 127 <= soc_top3[2].score) continue;       /* cannot enter the top 3 */
      int best = -128; unsigned bc = 0;
      for (unsigned c = 0; c < 80; c += 4) {
        unsigned wd = DDRW(cl->base + p * 80u + c);
        for (unsigned b = 0; b < 4; b++) { int x = (signed char)(wd >> (8u * b)); if (x > best) { best = x; bc = c + b; } }
      }
      int score = obj + best;
      for (unsigned k = 0; k < 3; k++) if (score > soc_top3[k].score) {
        for (unsigned j = 2; j > k; j--) soc_top3[j] = soc_top3[j - 1];
        soc_top3[k].score = score; soc_top3[k].scale = sc; soc_top3[k].x = p % ob->w; soc_top3[k].y = p / ob->w;
        soc_top3[k].cls = bc; soc_top3[k].obj = obj; soc_top3[k].clsv = best;
        break;
      }
    }
  }
}

void soc_npu_run(void) {
#ifdef SOC_SELFTEST
  soc_selftest();
#endif
  unsigned go = NPU(0x120);
  soc_first = (go >> 31) ? ((go >> 16) & 0xffu) : SOC_FIRST;
  soc_stop = (go >> 31) ? (go & 0xffffu) : SOC_STOP;
  NPU(0x104) = SOC_DESC; NPU(0x108) = soc_first; NPU(0x10C) = soc_stop;
  unsigned old = soc_set_trap();
  SOC(0x04) = 1u; SOC(0x08) = 1u; soc_irqs = 0;
  __asm__ volatile("csrs mie,%0" ::"r"(1u << 11));
  __asm__ volatile("csrsi mstatus,8");
  NPU(0x100) = 1u;
#ifdef SOC_CONCURRENT
  /* G4-b: while the NPU streams through v5_wdma, the CPU writes and verifies its own DDR words
   * (0x01E0_0000..) over the window, so both AXI masters contend for HMIC */
  unsigned conc_ops = 0, conc_bad = 0;
  for (unsigned n = 0; !soc_irqs && n < SOC_SPIN_LIMIT; n++) {
    unsigned a = 0x01e00000u + ((n & 1023u) << 2), v = (n + 1u) * 2654435761u;
    DDRW(a) = v;
    if (DDRW(a) != v) conc_bad++;
    conc_ops++;
  }
#else
  for (unsigned n = 0; !soc_irqs && n < SOC_SPIN_LIMIT; n++) __asm__ volatile("" ::: "memory");
#endif
  __asm__ volatile("csrci mstatus,8");
  __asm__ volatile("csrc mie,%0" ::"r"(1u << 11));
  SOC(0x08) = 0u;
  soc_restore_trap(old);
  soc_status = NPU(0x110); soc_err = (soc_status >> 8) & 0xffu; soc_cycles = NPU(0x118);
  NPU(0x124) = (soc_stop << 16) | (soc_err << 8) | ((soc_status >> 1) & 1u);
  soc_postprocess(soc_v320);
  soc_ok = soc_irqs == 1u && ((soc_status >> 1) & 1u) && soc_err == 0u;
#ifdef SOC_CONCURRENT
  ee_printf("SOC_CONC ops=%u bad=%u\n", conc_ops, conc_bad);
  if (conc_bad || conc_ops < 100u) soc_ok = 0;
#endif
#ifdef SOC_SELFTEST
  if (soc_selftest_fail) soc_ok = 0;
#endif
}

void soc_npu_report(void (*row)(unsigned)) {
  unsigned us = (unsigned)(((unsigned long long)soc_cycles * 4u) / 375u);
  unsigned fps100 = soc_cycles ? (unsigned)(9375000000ull / soc_cycles) : 0u;
  row(26); ee_printf("NPU YOLOX 320 L%u-%u IRQ%u %s", soc_first, soc_stop, soc_irqs, soc_ok ? "OK" : "ERR");
  row(27); ee_printf("NPU %u CYC %u.%03u MS %u.%02u FPS E%x", soc_cycles, us / 1000, us % 1000, fps100 / 100, fps100 % 100, soc_err);
  for (unsigned k = 0; k < 3; k++) {
    struct soc_det *d = &soc_top3[k];
    row(28 + k); ee_printf("CPU DET S%u X%u Y%u C%u %d %d", d->scale, d->x, d->y, d->cls, d->obj, d->clsv);
  }
  row(31); ee_printf("FNV %x %x %x", soc_sum[2] ^ soc_sum[1] ^ soc_sum[0], soc_sum[5] ^ soc_sum[4] ^ soc_sum[3], soc_sum[8] ^ soc_sum[7] ^ soc_sum[6]);
}
