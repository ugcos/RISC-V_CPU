// rvmon: boot monitor for soc_linux_top (local RAM firmware, Linux D2 + E1). Never writes local RAM outside its
// own stack/variables; every test and every load target is in the DDR window.
// On reset: banner, the D2 self-test (docs: tb/linux/d2_selftest.c, same tests without the echo step), then a
// command loop on the 16550 console (115200 8N1 at 100 MHz; -DSIM: divisor 1):
//   'L' load     + addr, len, crc32 (3 x LE32)  -> "OK" | "ERR range"; then blocks of <=1024 bytes, each
//                  followed by its LE32 crc32 -> "K" (stored) | "N" (resend); after the last block the region is
//                  re-read from DDR (D-cache invalidated) and checked against crc32 -> "DONE <crc>" | "ERR crc <crc>"
//   'V' verify   + addr, len, crc32 -> region already in DDR is checked -> "DONE <crc>" | "ERR crc <crc>"
//   'B' boot     + entry, dtb -> boots only if both lie in regions verified by L/V since reset, the DTB header
//                  magic is d00dfeed and its totalsize fits its region, and the self-test passed:
//                  "BOOT ..." then a0 = 0 (hart id), a1 = dtb, mcounteren = 7, MIE = 0, FENCE.I, jump to entry
//   'S' speed    + divisor (LE32) -> "OK <div>", switch, host confirms with 'Y' within 2 s -> "S OK" | "S REVERT"
//   't' self-test again, 'e' echo one line, anything else: help.
// Debug trace (-DTRACE build only, linked with tb/linux/rvmon_trace.ld: 12 KiB program, stack below 0x8000_3F00;
// the commands answer "ERR notrace" unless soc_ctrl status bit 2 says the trace is built, docs/linux/MMU_TRACE.md):
//   'T' dump     -> "TRACE <registers 0x40-0x78>", one line per ring entry (oldest first), "TRACE END" | "ERR notrace"
//   'C' config   + offset, value (2 x LE32; offset 0x40-0x7c) -> "OK" | "ERR notrace" | "ERR offset"
//   'B' re-arms the trace (keeping its configuration) right before the jump.
// Every reply is one text line. A byte gap longer than 2 s inside a command aborts it with "ERR timeout".
#include <stdint.h>
#define REG(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define UART 0x40002000u
#define CLINT 0x40010000u
#define CTRL 0x4000B000u
#define DDR 0xC0000000u
#define CACHE_CSR 0x40000100u
#define EXEC_WINDOW 0x10000000u           // executable/D-cacheable window (soc_linux_domain DdrExecBytes)
#ifdef SIM
#define UART_DIV 1u
#define TIMEOUT 2000000u
#else
#define UART_DIV 54u
#define TIMEOUT 200000000u                // 2 s at 100 MHz
#endif

#ifdef TRACE
#define STACK_TOP "0x80003f00"
#else
#define STACK_TOP "0x80001f00"
#endif
asm(".section .text.init, \"ax\"\n"
    ".globl _start\n"
    "_start:\n"
    "  li sp, " STACK_TOP "\n"
    "  la t0, trap_entry\n"
    "  csrw mtvec, t0\n"
    "  call main\n"
    "1: j 1b\n"
    ".text\n"
    ".globl trap_entry, boot_jump\n"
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
    "  mret\n"
    // boot_jump(entry, dtb): Linux RISC-V boot protocol, M-mode
    "boot_jump:\n"
    "  csrci mstatus, 8\n"
    "  csrw mie, zero\n"
    "  li t0, 7\n"
    "  csrw mcounteren, t0\n"
    "  fence.i\n"
    "  mv t1, a0\n"
    "  li a0, 0\n"
    "  jr t1\n");
void boot_jump(uint32_t entry, uint32_t dtb);

static volatile uint32_t irq_flags;
static uint32_t step, cap, selftest_ok;
static uint32_t reg_a[4], reg_n[4];       // regions verified since reset
// block buffer in the upper local RAM (0x8000_4000-0x8000_43FF), outside the 8 KiB boot image and its stack
#define BLK_SIZE 1024u
#define blk ((volatile uint8_t *)0x80004000u)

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
// CRC-32 (IEEE, reflected) table built at reset in the upper local RAM (0x8000_4400-0x8000_47FF)
#define crc_tab ((volatile uint32_t *)0x80004400u)
static void crc_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1));
        crc_tab[i] = c;
    }
}
static uint32_t crc32_upd(uint32_t c, uint8_t b) { return crc_tab[(c ^ b) & 0xff] ^ (c >> 8); }

void trap_c(void) {
    uint32_t cause, epc, tval;
    asm volatile("csrr %0, mcause" : "=r"(cause));
    asm volatile("csrr %0, mepc" : "=r"(epc));
    asm volatile("csrr %0, mtval" : "=r"(tval));
    if (cause == 0x80000007u) { REG(CLINT + 0x4004) = 0xffffffffu; REG(CLINT + 0x4000) = 0xffffffffu; irq_flags |= 1; return; }
    if (cause == 0x80000003u) { REG(CLINT) = 0; irq_flags |= 2; return; }
    puts_("FATAL trap cause="); puthex(cause); puts_(" epc="); puthex(epc); puts_(" tval="); puthex(tval); putc_('\n');
    for (;;) {}
}

// ---------------- D2 self-test ----------------
static int tfail(const char *what, uint32_t a, uint32_t got, uint32_t exp) {
    puts_("D2 FAIL "); putdec(step); putc_(' '); puts_(what);
    puts_(" addr="); puthex(a); puts_(" got="); puthex(got); puts_(" exp="); puthex(exp); putc_('\n');
    return 0;
}
static int selftest(void) {
    step = 1;
    uint32_t id = REG(CTRL), win = REG(CTRL + 0x14);
    puts_("SOC id="); puthex(id); kv(" ddr_window_bytes=", win); putc_('\n');
    if (id != 0x534f4231u) return tfail("soc id", CTRL, id, 0x534f4231u);
    if (win < (1u << 21) || (win & (win - 1))) return tfail("window", CTRL + 0x14, win, 0);
    step = 2;
    cap = win;
    for (int pat = 0; pat < 2; pat++) {
        uint32_t inv = pat ? 0xffffffffu : 0;
        REG(DDR) = 0x0A11A5ED ^ inv;
        for (uint32_t k = 20; (1u << k) < win; k++) {
            REG(DDR + (1u << k)) = (0x0A110000u | k) ^ inv;
            dinval();
            // the DDR bridge may still hold line DDR from the previous probe (its write went to another line):
            // read a different line first so this read comes from DDR itself
            (void)REG(DDR + 32);
            if (REG(DDR) != (0x0A11A5ED ^ inv)) { if ((1u << k) < cap) cap = 1u << k; break; }
        }
        dinval();
        for (uint32_t k = 20; (1u << k) < cap; k++) {
            uint32_t got = REG(DDR + (1u << k));
            if (got != ((0x0A110000u | k) ^ inv)) return tfail("alias", DDR + (1u << k), got, (0x0A110000u | k) ^ inv);
        }
    }
    puts_("CAP bytes="); putdec(cap); puts_(cap == win ? " (no alias inside the window)\n" : " (aliases above)\n");
    step = 3;
    uint32_t stride = cap / 4096;
    for (int pat = 0; pat < 2; pat++) {
        uint32_t inv = pat ? 0xffffffffu : 0;
        for (uint32_t i = 0; i < 4096; i++) { uint32_t a = DDR + i * stride + ((i * 68u) & (stride - 1) & ~3u); REG(a) = hash(a) ^ inv; }
        dinval();
        for (uint32_t i = 0; i < 4096; i++) {
            uint32_t a = DDR + i * stride + ((i * 68u) & (stride - 1) & ~3u), got = REG(a);
            if (got != (hash(a) ^ inv)) return tfail("sparse", a, got, hash(a) ^ inv);
        }
    }
    puts_("SPARSE ok points=8192\n");
    step = 4;
    uint32_t r = 12345;
    for (int i = 0; i < 256; i++) {
        r = hash(r + i);
        uint32_t a = DDR + (r % cap & ~3u), v = hash(a ^ r);
        REG(a) = v; dinval();
        uint32_t got = REG(a);
        if (got != v) return tfail("visibility", a, got, v);
    }
    uint32_t unc = cap > EXEC_WINDOW;
    if (unc) {
        for (int i = 0; i < 256; i++) {
            r = hash(r + i);
            uint32_t a = DDR + EXEC_WINDOW + (r % (cap - EXEC_WINDOW) & ~3u), v = hash(a ^ r);
            REG(a) = v;
            uint32_t got = REG(a);
            if (got != v) return tfail("visibility-uncached", a, got, v);
        }
    }
    puts_("VISIBILITY ok cached+invalidate=256"); puts_(unc ? " uncached=256\n" : " uncached=skipped\n");   // skipped: window <= 256 MiB
    step = 5;
    dinval();
    uint32_t sum = 0, t0 = mcycle();
    for (uint32_t i = 0; i < 64; i++) sum += REG(DDR + 0x00100000u + i * 32);
    uint32_t fill = (mcycle() - t0) / 64;
    t0 = mcycle();
    for (uint32_t i = 0; i < 64; i++) REG(DDR + 0x00200000u + i * 4) = i;
    uint32_t store = (mcycle() - t0) / 64, uload = 0;
    if (unc) {
        t0 = mcycle();
        for (uint32_t i = 0; i < 64; i++) sum += REG(DDR + EXEC_WINDOW + i * 4);
        uload = (mcycle() - t0) / 64;
    }
    kv("LATENCY line_fill_cycles=", fill); kv(" store_cycles=", store); kv(" uncached_load_cycles=", uload);
    puts_(" (sum "); puthex(sum); puts_(")\n");
    step = 6;
    uint32_t m0 = mtime_lo(), c0 = mcycle();
    while (mcycle() - c0 < 20000) {}
    uint32_t dm = mtime_lo() - m0, dc = mcycle() - c0;
    kv("CLINT mtime_delta=", dm); kv(" mcycle_delta=", dc); putc_('\n');
    if (dm == 0) return tfail("mtime stopped", CLINT + 0xBFF8, dm, dc);
    irq_flags = 0;
    REG(CLINT + 0x4004) = 0xffffffffu;
    REG(CLINT + 0x4000) = mtime_lo() + 2000;
    REG(CLINT + 0x4004) = REG(CLINT + 0xBFFC);
    asm volatile("csrs mie, %0" :: "r"(0x88));
    asm volatile("csrsi mstatus, 8");
    for (uint32_t i = 0; !(irq_flags & 1); i++) if (i > 1000000) return tfail("timer irq", CLINT + 0x4000, irq_flags, 1);
    REG(CLINT) = 1;
    for (uint32_t i = 0; !(irq_flags & 2); i++) if (i > 100000) return tfail("software irq", CLINT, irq_flags, 3);
    asm volatile("csrci mstatus, 8");
    asm volatile("csrw mie, zero");
    puts_("CLINT timer_irq=ok software_irq=ok\n");
    puts_("D2 PASS cap="); putdec(cap); kv(" fill=", fill); kv(" store=", store); kv(" uload=", uload); putc_('\n');
    return 1;
}

// ---------------- loader ----------------
static int getb(uint8_t *b) {                     // 1: byte, 0: timeout
    uint32_t t0 = mtime_lo();
    while (!(REG(UART + 20) & 1)) if (mtime_lo() - t0 > TIMEOUT) return 0;
    *b = (uint8_t)REG(UART);
    return 1;
}
static int get32(uint32_t *v) {
    uint8_t b; uint32_t x = 0;
    for (int i = 0; i < 4; i++) { if (!getb(&b)) return 0; x |= (uint32_t)b << (8 * i); }
    *v = x;
    return 1;
}
static uint32_t crc_ddr(uint32_t a, uint32_t n) {
    dinval();
    uint32_t c = 0xffffffffu;
    for (uint32_t i = 0; i < n; i++) c = crc32_upd(c, *(volatile uint8_t *)(uintptr_t)(a + i));
    return ~c;
}
static void forget(uint32_t a, uint32_t n) {      // drop verified regions overlapping [a, a+n)
    for (int i = 0; i < 4; i++) if (reg_n[i] && a < reg_a[i] + reg_n[i] && reg_a[i] < a + n) reg_n[i] = 0;
}
static void remember(uint32_t a, uint32_t n) {
    forget(a, n);
    for (int i = 0; i < 4; i++) if (!reg_n[i]) { reg_a[i] = a; reg_n[i] = n; return; }
    reg_a[0] = a; reg_n[0] = n;
}
static int verified(uint32_t a, uint32_t n) {     // [a, a+n) inside one verified region
    for (int i = 0; i < 4; i++) if (reg_n[i] && a >= reg_a[i] && a - reg_a[i] + n <= reg_n[i]) return 1;
    return 0;
}
static int range_ok(uint32_t a, uint32_t n) {
    uint32_t top = DDR + (cap < EXEC_WINDOW ? cap : EXEC_WINDOW);
    return n != 0 && (a & 3) == 0 && a >= DDR && a < top && n <= top - a;
}
static void finish_check(uint32_t a, uint32_t n, uint32_t crc) {
    uint32_t got = crc_ddr(a, n);
    if (got == crc) { remember(a, n); puts_("DONE "); puthex(got); putc_('\n'); }
    else { forget(a, n); puts_("ERR crc "); puthex(got); putc_('\n'); }
}
static void cmd_load(int payload) {
    uint32_t a, n, crc;
    if (!get32(&a) || !get32(&n) || !get32(&crc)) { puts_("ERR timeout\n"); return; }
    if (!range_ok(a, n)) { puts_("ERR range\n"); return; }
    if (!payload) { finish_check(a, n, crc); return; }
    forget(a, n);
    puts_("OK\n");
    uint32_t off = 0, naks = 0;
    while (off < n) {
        uint32_t m = n - off < BLK_SIZE ? n - off : BLK_SIZE, c = 0xffffffffu, bc;
        for (uint32_t i = 0; i < m; i++) { uint8_t b; if (!getb(&b)) { puts_("ERR timeout\n"); return; } blk[i] = b; c = crc32_upd(c, b); }
        if (!get32(&bc)) { puts_("ERR timeout\n"); return; }
        if (~c != bc) {
            if (++naks > 8) { puts_("ERR retries\n"); return; }
            puts_("N\n");
            continue;
        }
        naks = 0;
        for (uint32_t i = 0; i < m; i++) *(volatile uint8_t *)(uintptr_t)(a + off + i) = blk[i];
        off += m;
        puts_("K\n");
    }
    finish_check(a, n, crc);
}
#ifdef TRACE
#define TRC(o) REG(CTRL + (o))
static int has_trace(void) { return (REG(CTRL + 0x0c) & 4) && (TRC(0x64) >> 16) == 0x5452; }
static uint32_t trc_word(uint32_t ring, uint32_t idx, uint32_t w) {
    TRC(0x7c) = ring << 30 | idx << 5 | w;
    asm volatile("fence" ::: "memory");           // the select store completes before the data load
    return TRC(0x80);
}
static void cmd_trace(void) {
    static const char names[3] = {'R', 'D', 'A'};
    static const uint8_t words[3] = {17, 5, 4};
    if (!has_trace()) { puts_("ERR notrace\n"); return; }
    uint32_t st = TRC(0x64), depth = 1u << ((st >> 8) & 0xff);
    puts_("TRACE");
    for (uint32_t o = 0x40; o <= 0x78; o += 4) { putc_(' '); puthex(TRC(o)); }
    putc_('\n');
    for (uint32_t ring = 0; ring < 3; ring++) {
        uint32_t ptr = TRC(0x68 + 4 * ring), wrap = (st >> (4 + ring)) & 1;
        uint32_t n = wrap ? depth : ptr, start = wrap ? ptr : 0;
        for (uint32_t k = 0; k < n; k++) {
            uint32_t idx = (start + k) & (depth - 1);
            putc_(names[ring]); putc_(' '); puthex(idx);
            for (uint32_t w = 0; w < words[ring]; w++) { putc_(' '); puthex(trc_word(ring, idx, w)); }
            putc_('\n');
        }
    }
    puts_("TRACE END\n");
}
static void cmd_trace_cfg(void) {
    uint32_t o, v;
    if (!get32(&o) || !get32(&v)) { puts_("ERR timeout\n"); return; }
    if (!has_trace()) { puts_("ERR notrace\n"); return; }
    if (o < 0x40 || o > 0x7c || (o & 3)) { puts_("ERR offset\n"); return; }
    TRC(o) = v;
    puts_("OK\n");
}
#endif
static void set_div(uint32_t d) {                // after the line has drained (TEMT)
    while (!(REG(UART + 20) & 0x40)) {}
    REG(UART + 12) = 0x83; REG(UART + 0) = d & 0xff; REG(UART + 4) = (d >> 8) & 0xff; REG(UART + 12) = 0x03;
}
// 'S' + LE32 divisor: "OK <div>" at the old rate, switch, then the host must send 'Y' at the new rate within 2 s
// ("S OK"); otherwise rvmon returns to the default divisor and says "S REVERT" there.
static void cmd_speed(void) {
    uint32_t d; uint8_t b;
    if (!get32(&d)) { puts_("ERR timeout\n"); return; }
    if (d == 0 || d > 0xffff) { puts_("ERR divisor\n"); return; }
    puts_("OK "); putdec(d); putc_('\n');
    set_div(d);
    while (REG(UART + 20) & 1) (void)REG(UART);   // drop anything received during the switch
    if (getb(&b) && b == 'Y') { puts_("S OK\n"); return; }
    set_div(UART_DIV);
    puts_("S REVERT\n");
}
static void cmd_boot(void) {
    uint32_t entry, dtb;
    if (!get32(&entry) || !get32(&dtb)) { puts_("ERR timeout\n"); return; }
    if (!selftest_ok) { puts_("ERR selftest\n"); return; }
    if (!verified(entry, 4) || !verified(dtb, 40)) { puts_("ERR not verified\n"); return; }
    dinval();
    volatile uint8_t *h = (volatile uint8_t *)(uintptr_t)dtb;
    uint32_t magic = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];
    uint32_t size = (uint32_t)h[4] << 24 | (uint32_t)h[5] << 16 | (uint32_t)h[6] << 8 | h[7];
    if (magic != 0xd00dfeedu || !verified(dtb, size)) { puts_("ERR dtb "); puthex(magic); putc_('\n'); return; }
    puts_("BOOT entry="); puthex(entry); puts_(" dtb="); puthex(dtb); putc_('\n');
    while (!(REG(UART + 20) & 0x40)) {}             // TEMT: the line has drained
    set_div(UART_DIV);                              // the kernel's console starts from the default rate
    REG(CLINT + 0x4004) = 0xffffffffu; REG(CLINT + 0x4000) = 0xffffffffu; REG(CLINT) = 0;
#ifdef TRACE
    if (has_trace()) TRC(0x40) = TRC(0x40) | 0x80000000u;   // re-arm: record from the jump on
#endif
    boot_jump(entry, dtb);
}

int main(void) {
    REG(UART + 12) = 0x83; REG(UART + 0) = UART_DIV & 0xff; REG(UART + 4) = UART_DIV >> 8;
    REG(UART + 12) = 0x03; REG(UART + 8) = 0x07;
    crc_init();
    puts_("\nRVMON 1 riscvcpu Linux SoC\n");
    selftest_ok = selftest();
    for (;;) {
        puts_("MON>\n");
        uint8_t c;
        while (!(REG(UART + 20) & 1)) {}
        c = (uint8_t)REG(UART);
        if (c == 'L') cmd_load(1);
        else if (c == 'V') cmd_load(0);
        else if (c == 'B') cmd_boot();
        else if (c == 'S') cmd_speed();
        else if (c == 't') selftest_ok = selftest();
#ifdef TRACE
        else if (c == 'T') cmd_trace();
        else if (c == 'C') cmd_trace_cfg();
#endif
        else if (c == 'e') {
            puts_("ECHO?\n");
            uint8_t b;
            while (getb(&b) && b != '\n') putc_(b);
            putc_('\n');
        } else if (c != '\r' && c != '\n') puts_("? L V B S t e\n");
    }
}
