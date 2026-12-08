/* cmrun stub C part (stub.S calls these; layout docs/soc/cmrun.md). Runs from DDR with its stack in DDR and never
 * relies on the local RAM. The header at 0xC000_1F00 is written by scripts/linux/build_cmrun.py. */
#include <stdint.h>
#define REG(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define UART 0x40002000u
#define LRAM 0x80000000u
#define LRAM_BYTES 0x8000u
#define LRAM_DATA_END 0x80007fe0u                /* cpu_subsys NormalRamLimit: 0x8000_7FE0+ is not RAM on the D side */
#define CHUNK 0x2000u                       /* pango_exec_ram: four 8 KiB blocks, each initialised from the same image */
#define HDR 0xC0001F00u
#define HDR_MAGIC 0x4e55524du                /* "MRUN" */
#define CM_IMG 0xC0002000u
#define RVMON_IMG 0xC000A000u
#define STACK_LO 0xC000F000u
#define STACK_TOP 0xC0010000u
#define PAINT 0x57ac57acu

static void putc_(char c) { while (!(REG(UART + 20) & 0x20)) {} REG(UART) = (uint8_t)c; }
static void puts_(const char *s) { while (*s) putc_(*s++); }
static void puthex(uint32_t v) { for (int i = 28; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]); }
static void putdec(uint32_t v) {
    char b[12]; int n = 0;
    do { b[n++] = (char)('0' + v % 10); v /= 10; } while (v);
    while (n) putc_(b[--n]);
}
static uint32_t trap_seen = 0;               /* in .data (built with -fno-zero-initialized-in-bss): part of the blob */
static uint32_t trap_info[3] = {0, 0, 0};

uint32_t stub_start(void) {
    uint32_t sp;
    asm volatile("mv %0, sp" : "=r"(sp));
    for (uint32_t a = STACK_LO; a < sp - 256; a += 4) REG(a) = PAINT;   /* stub stack high-water paint */
    uint32_t cm_len = REG(HDR + 4), rv_len = REG(HDR + 8);
    puts_("CMRUN START cm_bytes="); putdec(cm_len); puts_(" rvmon_bytes="); putdec(rv_len); putc_('\n');
    if (REG(HDR) != HDR_MAGIC || cm_len == 0 || cm_len > 0x7800u || rv_len != CHUNK) {
        puts_("CMRUN ERR header\n"); return 0;
    }
    for (uint32_t i = 0; i < cm_len; i += 4) REG(LRAM + i) = REG(CM_IMG + i);
    for (uint32_t i = 0; i < cm_len; i += 4)
        if (REG(LRAM + i) != REG(CM_IMG + i)) { puts_("CMRUN ERR copy addr="); puthex(LRAM + i); putc_('\n'); return 0; }
    puts_("CMRUN COPY OK\n");
    return LRAM;
}

void stub_resume(void) { puts_("CMRUN RESUME\n"); }

void stub_trap(uint32_t cause, uint32_t epc, uint32_t tval) {
    if (trap_seen) { puts_("CMRUN ERR double trap, press KEY0\n"); for (;;) {} }
    trap_seen = 1; trap_info[0] = cause; trap_info[1] = epc; trap_info[2] = tval;
    puts_("CMRUN TRAP mcause="); puthex(cause); puts_(" mepc="); puthex(epc); puts_(" mtval="); puthex(tval); putc_('\n');
}

void stub_restore(void) {
    for (uint32_t c = 0; c < LRAM_BYTES; c += CHUNK)
        for (uint32_t i = 0; i < CHUNK && LRAM + c + i < LRAM_DATA_END; i += 4) REG(LRAM + c + i) = REG(RVMON_IMG + i);
    for (uint32_t c = 0; c < LRAM_BYTES; c += CHUNK)
        for (uint32_t i = 0; i < CHUNK && LRAM + c + i < LRAM_DATA_END; i += 4)
            if (REG(LRAM + c + i) != REG(RVMON_IMG + i)) {
                puts_("CMRUN ERR restore addr="); puthex(LRAM + c + i); puts_(", press KEY0\n"); for (;;) {}
            }
    uint32_t low = STACK_TOP;
    for (uint32_t a = STACK_LO; a < STACK_TOP; a += 4) if (REG(a) != PAINT) { low = a; break; }
    puts_("CMRUN STUBSTACK used="); putdec(STACK_TOP - low); puts_(" limit="); putdec(STACK_TOP - STACK_LO); putc_('\n');
    puts_("CMRUN RESTORE OK, rvmon restart\n");
    while (!(REG(UART + 20) & 0x40)) {}      /* TEMT: the line has drained before rvmon reprograms the UART */
}
