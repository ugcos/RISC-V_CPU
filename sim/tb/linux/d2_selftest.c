// Linux D2 board self-test (local RAM firmware for soc_linux_top). Touches only the DDR window, never the
// local RAM that holds this code, its stack (0x8000_1F00 down) and tohost. Console: 16550 at 0x4000_2000,
// 115200 8N1 at 100 MHz (divisor 54); -DSIM uses divisor 1 for the simulation UART model.
//   1 SoC ID, DDR window size (soc_ctrl)
//   2 capacity / address alias: marker at base, then 2^k offsets (k = 20 .. log2(window)-1), two data patterns,
//     each step re-checks the base; afterwards every location is read back after a D-cache invalidate
//   3 sparse full-window read/write: 4096 points spread over the window, address hash and its complement
//   4 write-then-read visibility: store, D-cache invalidate (next load goes to DDR), load, 256 random addresses;
//     plus plain store/load pairs above the cacheable window when the window is larger than 256 MiB
//   5 latency with mcycle: D-cache line fill (8 x 32-bit reads), blocking write-through store, uncached load
//   6 CLINT: mtime vs mcycle rate, timer interrupt, software interrupt
//   7 UART: "ECHO?" then echo one line (timeout 30 s of mtime; reports ECHO TIMEOUT, not a failure)
// Final line "D2 PASS cap=... " or "D2 FAIL <step> ..."; tohost (0x8000_1FF0) = 1 / 3.
#include <stdint.h>
#define REG(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define UART 0x40002000u
#define CLINT 0x40010000u
#define CTRL 0x4000B000u
#define DDR 0xC0000000u
#define CACHE_CSR 0x40000100u
#define EXEC_WINDOW 0x10000000u           // cacheable window of soc_linux_domain (provisional 256 MiB)
#ifdef SIM
#define UART_DIV 1u
#define ECHO_TICKS 2000000u
#else
#define UART_DIV 54u
#define ECHO_TICKS 3000000000u            // 30 s at 100 MHz
#endif

asm(".section .text.init, \"ax\"\n"
    ".globl _start\n"
    "_start:\n"
    "  li sp, 0x80001f00\n"
    "  la t0, trap_entry\n"
    "  csrw mtvec, t0\n"
    "  call main\n"
    "1: j 1b\n"
    ".text\n"
    ".globl trap_entry\n"
    "trap_entry:\n"
    "  addi sp, sp, -64\n"
    "  sw ra, 0(sp)\n  sw t0, 4(sp)\n  sw t1, 8(sp)\n  sw t2, 12(sp)\n"
    "  sw a0, 16(sp)\n  sw a1, 20(sp)\n  sw a2, 24(sp)\n  sw a3, 28(sp)\n"
    "  sw a4, 32(sp)\n  sw a5, 36(sp)\n  sw a6, 40(sp)\n  sw a7, 44(sp)\n"
    "  sw t3, 48(sp)\n  sw t4, 52(sp)\n  sw t5, 56(sp)\n  sw t6, 60(sp)\n"
    "  call trap_c\n"
    "  lw ra, 0(sp)\n  lw t0, 4(sp)\n  lw t1, 8(sp)\n  lw t2, 12(sp)\n"
    "  lw a0, 16(sp)\n  lw a1, 20(sp)\n  lw a2, 24(sp)\n  lw a3, 28(sp)\n"
    "  lw a4, 32(sp)\n  lw a5, 36(sp)\n  lw a6, 40(sp)\n  lw a7, 44(sp)\n"
    "  lw t3, 48(sp)\n  lw t4, 52(sp)\n  lw t5, 56(sp)\n  lw t6, 60(sp)\n"
    "  addi sp, sp, 64\n"
    "  mret\n");

static volatile uint32_t irq_flags;
static uint32_t step;

static void putc_(char c) { while (!(REG(UART + 20) & 0x20)) {} REG(UART) = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void puthex(uint32_t v) { for (int i = 28; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]); }
static void putdec(uint32_t v) {
    char b[12]; int n = 0;
    do { b[n++] = '0' + v % 10; v /= 10; } while (v);
    while (n) putc_(b[--n]);
}
static void kv(const char *k, uint32_t v) { puts_(k); putdec(v); }
static uint32_t mcycle(void) { uint32_t v; asm volatile("csrr %0, mcycle" : "=r"(v)); return v; }
static uint32_t mtime_lo(void) { return REG(CLINT + 0xBFF8); }
static void dinval(void) { REG(CACHE_CSR) = 0x15; }   // invalidate | global | D-cache (write-through: no data loss)
static uint32_t hash(uint32_t a) { a ^= a >> 16; a *= 0x7feb352d; a ^= a >> 15; a *= 0x846ca68b; return a ^ (a >> 16); }
static void finish(int ok) {
    REG(0x80001ff0) = ok ? 1 : 3;
    for (;;) {}
}
static void fail(const char *what, uint32_t a, uint32_t got, uint32_t exp) {
    puts_("D2 FAIL "); putdec(step); putc_(' '); puts_(what);
    puts_(" addr="); puthex(a); puts_(" got="); puthex(got); puts_(" exp="); puthex(exp); putc_('\n');
    finish(0);
}

void trap_c(void) {
    uint32_t cause, epc, tval;
    asm volatile("csrr %0, mcause" : "=r"(cause));
    asm volatile("csrr %0, mepc" : "=r"(epc));
    asm volatile("csrr %0, mtval" : "=r"(tval));
    if (cause == 0x80000007u) { REG(CLINT + 0x4004) = 0xffffffffu; REG(CLINT + 0x4000) = 0xffffffffu; irq_flags |= 1; return; }
    if (cause == 0x80000003u) { REG(CLINT) = 0; irq_flags |= 2; return; }
    puts_("D2 FAIL trap cause="); puthex(cause); puts_(" epc="); puthex(epc); puts_(" tval="); puthex(tval); putc_('\n');
    finish(0);
}

int main(void) {
    REG(UART + 12) = 0x83; REG(UART + 0) = UART_DIV & 0xff; REG(UART + 4) = UART_DIV >> 8;
    REG(UART + 12) = 0x03; REG(UART + 8) = 0x07;
    puts_("\nD2 START\n");
    // 1
    step = 1;
    uint32_t id = REG(CTRL), win = REG(CTRL + 0x14);
    puts_("SOC id="); puthex(id); kv(" ddr_window_bytes=", win); putc_('\n');
    if (id != 0x534f4231u) fail("soc id", CTRL, id, 0x534f4231u);
    if (win < (1u << 21) || (win & (win - 1))) fail("window", CTRL + 0x14, win, 0);
    // 2 capacity / alias
    step = 2;
    uint32_t cap = win;
    for (int pat = 0; pat < 2; pat++) {
        uint32_t inv = pat ? 0xffffffffu : 0;
        REG(DDR) = 0x0A11A5ED ^ inv;
        for (uint32_t k = 20; (1u << k) < win; k++) {
            REG(DDR + (1u << k)) = (0x0A110000u | k) ^ inv;
            dinval();
            if (REG(DDR) != (0x0A11A5ED ^ inv)) { if ((1u << k) < cap) cap = 1u << k; break; }
        }
        dinval();
        for (uint32_t k = 20; (1u << k) < cap; k++) {
            uint32_t got = REG(DDR + (1u << k));
            if (got != ((0x0A110000u | k) ^ inv)) fail("alias", DDR + (1u << k), got, (0x0A110000u | k) ^ inv);
        }
    }
    puts_("CAP bytes="); putdec(cap); puts_(cap == win ? " (no alias inside the window)\n" : " (aliases above)\n");
    // 3 sparse full range
    step = 3;
    uint32_t stride = cap / 4096;
    for (int pat = 0; pat < 2; pat++) {
        uint32_t inv = pat ? 0xffffffffu : 0;
        for (uint32_t i = 0; i < 4096; i++) { uint32_t a = DDR + i * stride + ((i * 68u) & (stride - 1) & ~3u); REG(a) = hash(a) ^ inv; }
        dinval();
        for (uint32_t i = 0; i < 4096; i++) {
            uint32_t a = DDR + i * stride + ((i * 68u) & (stride - 1) & ~3u), got = REG(a);
            if (got != (hash(a) ^ inv)) fail("sparse", a, got, hash(a) ^ inv);
        }
    }
    puts_("SPARSE ok points=8192\n");
    // 4 write-then-read visibility
    step = 4;
    uint32_t r = 12345;
    for (int i = 0; i < 256; i++) {
        r = hash(r + i);
        uint32_t a = DDR + (r % cap & ~3u), v = hash(a ^ r);
        REG(a) = v; dinval();
        uint32_t got = REG(a);
        if (got != v) fail("visibility", a, got, v);
    }
    uint32_t unc = 0;
    if (cap > EXEC_WINDOW) {
        for (int i = 0; i < 256; i++) {
            r = hash(r + i);
            uint32_t a = DDR + EXEC_WINDOW + (r % (cap - EXEC_WINDOW) & ~3u), v = hash(a ^ r);
            REG(a) = v;
            uint32_t got = REG(a);
            if (got != v) fail("visibility-uncached", a, got, v);
        }
        unc = 1;
    }
    puts_("VISIBILITY ok cached+invalidate=256"); puts_(unc ? " uncached=256\n" : " uncached=skipped(window<=256MiB)\n");
    // 5 latency (cycles of the 100 MHz CPU clock)
    step = 5;
    dinval();
    uint32_t sum = 0, t0 = mcycle();
    for (uint32_t i = 0; i < 64; i++) sum += REG(DDR + 0x00100000u + i * 32);
    uint32_t fill = (mcycle() - t0) / 64;
    t0 = mcycle();
    for (uint32_t i = 0; i < 64; i++) REG(DDR + 0x00200000u + i * 4) = i;
    uint32_t store = (mcycle() - t0) / 64;
    uint32_t uload = 0;
    if (cap > EXEC_WINDOW) {
        t0 = mcycle();
        for (uint32_t i = 0; i < 64; i++) sum += REG(DDR + EXEC_WINDOW + i * 4);
        uload = (mcycle() - t0) / 64;
    }
    kv("LATENCY line_fill_cycles=", fill); kv(" store_cycles=", store); kv(" uncached_load_cycles=", uload);
    puts_(" (sum "); puthex(sum); puts_(")\n");
    // 6 CLINT
    step = 6;
    uint32_t m0 = mtime_lo(), c0 = mcycle();
    while (mcycle() - c0 < 20000) {}
    uint32_t dm = mtime_lo() - m0, dc = mcycle() - c0;
    kv("CLINT mtime_delta=", dm); kv(" mcycle_delta=", dc); putc_('\n');
    if (dm == 0) fail("mtime stopped", CLINT + 0xBFF8, dm, dc);
    irq_flags = 0;
    REG(CLINT + 0x4004) = 0xffffffffu;
    REG(CLINT + 0x4000) = mtime_lo() + 2000;
    REG(CLINT + 0x4004) = REG(CLINT + 0xBFFC);
    asm volatile("csrs mie, %0" :: "r"(0x88));
    asm volatile("csrsi mstatus, 8");
    for (uint32_t i = 0; !(irq_flags & 1); i++) if (i > 1000000) fail("timer irq", CLINT + 0x4000, irq_flags, 1);
    REG(CLINT) = 1;
    for (uint32_t i = 0; !(irq_flags & 2); i++) if (i > 100000) fail("software irq", CLINT, irq_flags, 3);
    asm volatile("csrci mstatus, 8");
    puts_("CLINT timer_irq=ok software_irq=ok\n");
    // 7 UART echo
    step = 7;
    puts_("ECHO?\n");
    char line[64]; int n = 0;
    uint32_t e0 = mtime_lo(), timed_out = 0;
    for (;;) {
        if (REG(UART + 20) & 1) {
            char c = (char)REG(UART);
            if (c == '\r') continue;
            putc_(c);
            if (c == '\n') break;
            if (n < 63) line[n++] = c;
        } else if (mtime_lo() - e0 > ECHO_TICKS) { timed_out = 1; break; }
    }
    line[n] = 0;
    if (timed_out) puts_("ECHO TIMEOUT\n"); else { puts_("ECHO ok len="); putdec(n); putc_('\n'); }
    puts_("D2 PASS cap="); putdec(cap); kv(" fill=", fill); kv(" store=", store); kv(" uload=", uload);
    kv(" echo=", !timed_out); putc_('\n');
    finish(1);
    return 0;
}
