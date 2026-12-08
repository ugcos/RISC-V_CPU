// npuctl: Linux user-space control of the V5 NPU in soc_linux_npu_top (docs/soc/linux_npu_eth_plan.md, contract C1).
// Uses /dev/mem (CONFIG_DEVMEM=y, STRICT_DEVMEM off in the riscvcpu kernel); no driver, no interrupt (polling).
//   MMIO  0x4002_0000 (64 KiB): NPU register r at 0x4002_0000 + r (same numbers as v5proto REGRD/REGWR)
//   DMA   0xD000_0000 (256 MiB): NPU address a at 0xD000_0000 + a, not cached by the CPU (above the D-cache window)
// Commands (exit 0 = ok, 1 = usage, 2 = /dev/mem, 3 = not owner / busy, 4 = NPU error, 5 = timeout, 6 = data mismatch):
//   npuctl probe                         IDs, owner, DDR/DMA/Ethernet status
//   npuctl claim | release               take / give back OWNER (the PC's DMA commands answer busy while Linux owns it)
//   npuctl run [desc first stop [ms]]    start the NPU (default desc 0x100000, layers 0..0xffff, 10000 ms), poll DONE
//   npuctl perf LAYER                    the 8 perf words of one layer
//   npuctl crc ADDR LEN                  CRC32 (zlib) of NPU memory, comparable with the PC's DDRCRC
//   npuctl load ADDR FILE | save ADDR LEN FILE
//   npuctl memtest [ADDR LEN]            pattern write/read in the NPU window (default the Linux scratch 0x0F00_0000, 1 MiB)
//   npuctl watch [SECONDS]               one NPU status line per second: owner, busy, runs/s, cycles, Ethernet packets
//   npuctl detect [THR [RATIO [norun]]]  run the net (needs claim) and decode + NMS the heads on the CPU; boxes / RATIO
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define MMIO_BASE 0x40020000u
#define MMIO_SIZE 0x10000u
#define WIN_BASE 0xD0000000u
#define WIN_SIZE 0x10000000u
enum { R_ID = 0x000, R_STATUS = 0x008, R_CLEAR = 0x084, R_CTRL = 0x100, R_DESC = 0x104, R_FIRST = 0x108, R_STOP = 0x10C,
       R_NSTAT = 0x110, R_LAYER = 0x114, R_CYCLES = 0x118, R_ETH = 0x130, R_OWNER = 0x1C0, R_INTEG = 0x1C4, R_PERF = 0x1000 };

static volatile uint32_t *mmio;
static int memfd = -1;

static uint32_t rd(uint32_t r) { return mmio[r / 4]; }
static void wr(uint32_t r, uint32_t v) { __sync_synchronize(); mmio[r / 4] = v; __sync_synchronize(); }
static double now_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1e3 + t.tv_nsec / 1e6; }

static void *map(uint32_t pa, uint32_t len) {
#ifdef NPUCTL_HOST_TEST   // PC check of `detect ... norun`: memfd is a file image of the NPU window (registers at its end)
    pa = pa >= WIN_BASE ? pa - WIN_BASE : WIN_SIZE;
#endif
    void *p = mmap(0, len, PROT_READ | PROT_WRITE, MAP_SHARED, memfd, pa);
    if (p == MAP_FAILED) { perror("mmap /dev/mem"); exit(2); }
    return p;
}
static volatile uint8_t *win(uint32_t addr, uint32_t len) {     // NPU address range -> mapping (page aligned inside)
    if (addr >= WIN_SIZE || len > WIN_SIZE - addr) { fprintf(stderr, "address outside the NPU window\n"); exit(1); }
    uint32_t off = addr & 0xFFFu;
    return (volatile uint8_t *)map(WIN_BASE + addr - off, (len + off + 0xFFFu) & ~0xFFFu) + off;
}
static uint32_t crc32_(const volatile uint8_t *p, uint32_t n) {
    uint32_t c = 0xFFFFFFFFu;
    for (uint32_t i = 0; i < n; i++) { c ^= p[i]; for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0xEDB88320u & -(c & 1)); }
    return ~c;
}
static int need_owner(void) {
    if ((rd(R_OWNER) & 1) == 0) { fprintf(stderr, "Linux does not own the NPU (npuctl claim)\n"); return 3; }
    return 0;
}

// ---- watch: one status line per second (Ctrl+C stops). NPU runs are counted by polling every 2 ms (a run is ~80 ms).
static int watch(int seconds) {
    setvbuf(stdout, 0, _IOLBF, 0);
    uint32_t last_cyc = rd(R_CYCLES), e0 = rd(R_ETH), runs = 0, total = 0, cyc = last_cyc;
    int busy0 = rd(R_NSTAT) & 1, counted = busy0;
    double t0 = now_ms(), tick = t0;
    for (int s = 0; !seconds || s < seconds;) {
        uint32_t ns = rd(R_NSTAT);
        int busy = ns & 1;
        if (busy && !busy0) { runs++; counted = 1; }             // run started
        if (!busy) {
            cyc = rd(R_CYCLES);
            if (cyc != last_cyc) { if (!counted) runs++; last_cyc = cyc; }   // run finished (or one shorter than 2 ms)
            counted = 0;
        }
        busy0 = busy;
        double t = now_ms();
        if (t - tick >= 1000.0) {
            uint32_t e = rd(R_ETH), own = rd(R_OWNER);
            total += runs;
            printf("[%4.0fs] NPU %-4s owner %-5s | %2u runs/s (total %u) | last %u cyc = %.1f ms, layer %u, err %02x | eth rx +%u\n",
                   (t - t0) / 1000.0, busy ? "BUSY" : "idle", own & 1 ? "LINUX" : "HOST", runs, total, cyc, cyc / 93750.0,
                   rd(R_LAYER), (ns >> 8) & 0xFF, ((e >> 20) - (e0 >> 20)) & 0xFFF);
            e0 = e; runs = 0; tick += 1000.0; s++;
        }
        usleep(2000);
    }
    return 0;
}

// ---- detect: run the network (Linux owns the NPU) and decode the 9 INT8 heads on the CPU (YOLOX decode + class-aware
// NMS 0.65, same as sw/host_decode.py). Head layout and scales come from /tmp/n.meta (written by the PC web UI or
// make_meta in npu_webui.py): lines "size S", "last L" (stop layer) and "head NAME BASE H W C STRIDE SCALE" in reg/obj/cls x level 0..2 order.
static const char *const COCO[80] = {
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush"};
typedef struct { uint32_t base, h, w, c, stride; float scale; } head_t;
typedef struct { float x1, y1, x2, y2, s; int cls, idx; } det_t;

static int8_t *read_head(const head_t *v) {      // word reads of the uncached window, then keep C of each pixel
    uint32_t n = v->h * v->w * v->stride, nw = (n + 3) / 4;
    volatile uint32_t *s = (volatile uint32_t *)win(v->base, nw * 4);
    uint32_t *raw = malloc(nw * 4);
    for (uint32_t i = 0; i < nw; i++) raw[i] = s[i];
    int8_t *out = malloc(v->h * v->w * v->c);
    for (uint32_t p = 0; p < v->h * v->w; p++) memcpy(out + p * v->c, (uint8_t *)raw + p * v->stride, v->c);
    free(raw);
    return out;
}
static int by_score(const void *a, const void *b) {      // descending score, then original order (stable)
    const det_t *x = a, *y = b;
    return x->s != y->s ? (x->s < y->s ? 1 : -1) : x->idx - y->idx;
}
static float iou(const det_t *a, const det_t *b) {
    float w = fminf(a->x2, b->x2) - fmaxf(a->x1, b->x1), h = fminf(a->y2, b->y2) - fmaxf(a->y1, b->y1);
    float inter = (w > 0 ? w : 0) * (h > 0 ? h : 0);
    return inter / ((a->x2 - a->x1) * (a->y2 - a->y1) + (b->x2 - b->x1) * (b->y2 - b->y1) - inter);
}
static int detect(float thr, float ratio, int run) {
    head_t hv[9]; int size = 0, nh = 0, last = 0xFFFF;
    const char *mp = getenv("NPU_META") ? getenv("NPU_META") : "/tmp/n.meta";
    FILE *f = fopen(mp, "r");
    if (!f) { perror(mp); return 1; }
    char line[256], name[64];
    while (fgets(line, sizeof line, f)) {
        if (sscanf(line, "size %d", &size) == 1 || sscanf(line, "last %d", &last) == 1) continue;
        if (nh < 9 && sscanf(line, "head %63s %i %u %u %u %u %f", name, (int *)&hv[nh].base, &hv[nh].h, &hv[nh].w, &hv[nh].c,
                             &hv[nh].stride, &hv[nh].scale) == 7) nh++;
    }
    fclose(f);
    if (nh != 9 || !size) { fprintf(stderr, "%s: need size + 9 head lines\n", mp); return 1; }
    double t0 = now_ms(), t1 = t0;
    if (run) {
        int e = need_owner(); if (e) return e;
        if (rd(R_NSTAT) & 1) { fprintf(stderr, "NPU busy\n"); return 3; }
        wr(R_CLEAR, 1); wr(R_DESC, 0x00100000u); wr(R_FIRST, 0); wr(R_STOP, (uint32_t)last);
        wr(R_CTRL, 1);
        uint32_t ns;
        while (!((ns = rd(R_NSTAT)) & 2)) if (now_ms() - t0 > 10000) { fprintf(stderr, "timeout, layer %u\n", rd(R_LAYER)); return 5; }
        if ((ns >> 8) & 0xFF) { fprintf(stderr, "NPU error %02x\n", (ns >> 8) & 0xFF); return 4; }
        t1 = now_ms();
    }
    int cap = 256, n = 0;
    det_t *d = malloc(cap * sizeof *d);
    static const int STRIDES[3] = {8, 16, 32};
    for (int k = 0; k < 3; k++) {
        const head_t *rv = &hv[3 * k], *ov = &hv[3 * k + 1], *cv = &hv[3 * k + 2];
        int8_t *reg = read_head(rv), *obj = read_head(ov), *cls = read_head(cv);
        float sig_obj[256], sig_cls[256], ex[256];                 // per-tensor tables over all int8 codes
        for (int q = -128; q < 128; q++) {
            sig_obj[q + 128] = 1.0f / (1.0f + expf(-(float)(q * (double)ov->scale)));
            sig_cls[q + 128] = 1.0f / (1.0f + expf(-(float)(q * (double)cv->scale)));
            ex[q + 128] = expf((float)(q * (double)rv->scale));
        }
        for (uint32_t y = 0; y < rv->h; y++)
            for (uint32_t x = 0; x < rv->w; x++) {
                uint32_t p = y * rv->w + x;
                float so = sig_obj[obj[p] + 128];
                if (so < thr) continue;                             // score = obj * cls <= obj
                const int8_t *cp = cls + p * 80;
                int best = 0;
                for (int c = 1; c < 80; c++) if (cp[c] > cp[best]) best = c;
                float s = so * sig_cls[cp[best] + 128];
                if (s < thr) continue;
                const int8_t *r = reg + p * 4;
                float st = STRIDES[k], cx = ((float)(r[0] * (double)rv->scale) + x) * st,
                      cy = ((float)(r[1] * (double)rv->scale) + y) * st, w = ex[r[2] + 128] * st, h = ex[r[3] + 128] * st;
                if (n == cap) d = realloc(d, (cap *= 2) * sizeof *d);
                d[n] = (det_t){cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2, s, best, n};
                n++;
            }
        free(reg); free(obj); free(cls);
    }
    qsort(d, n, sizeof *d, by_score);
    int kept = 0;
    for (int i = 0; i < n; i++) {                           // greedy class-aware NMS, suppress IoU > 0.65
        int ok = 1;
        for (int j = 0; j < kept && ok; j++) if (d[j].cls == d[i].cls && iou(&d[j], &d[i]) > 0.65f) ok = 0;
        if (ok) d[kept++] = d[i];
    }
    double t2 = now_ms();
    for (int i = 0; i < kept; i++)
        printf("DET %-14s %.3f  box %.1f %.1f %.1f %.1f  c%d\n", COCO[d[i].cls], d[i].s, d[i].x1 / ratio, d[i].y1 / ratio,
               d[i].x2 / ratio, d[i].y2 / ratio, d[i].cls);
    printf("DETECT n=%d thr=%.2f size=%d npu %.2f ms (%u cyc) wall %.1f ms, decode+nms on CPU %.1f ms\nDETECT_END\n", kept, thr,
           size, run ? rd(R_CYCLES) / 93750.0 : 0.0, run ? rd(R_CYCLES) : 0, t1 - t0, t2 - t1);
    free(d);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: npuctl probe|claim|release|run|perf|crc|load|save|memtest|watch|detect ...\n"); return 1; }
#ifdef NPUCTL_HOST_TEST
    memfd = open(getenv("NPU_MEM_FILE"), O_RDWR);
#else
    memfd = open("/dev/mem", O_RDWR | O_SYNC);
#endif
    if (memfd < 0) { perror("/dev/mem"); return 2; }
    mmio = map(MMIO_BASE, MMIO_SIZE);
    const char *c = argv[1];
    if (!strcmp(c, "probe")) {
        uint32_t id = rd(R_ID), integ = rd(R_INTEG), own = rd(R_OWNER), st = rd(R_STATUS), ns = rd(R_NSTAT);
        printf("id %08x integ %08x owner %s%s win_err %u\n", id, integ, own & 1 ? "LINUX" : "HOST",
               own & 2 ? " (cpu reset)" : "", own >> 31);
        printf("ddr_ready %u rd_err %u wr_err %u  npu busy %u done %u err %02x layer %u cycles %u\n", st & 1, (st >> 2) & 1,
               (st >> 3) & 1, ns & 1, (ns >> 1) & 1, (ns >> 8) & 0xFF, rd(R_LAYER), rd(R_CYCLES));
        uint32_t e = rd(R_ETH);
        printf("eth locked %u good %u drop %u sent %u  link ok/crc %08x\n", e & 1, e >> 20, (e >> 8) & 0xFFF, (e >> 2) & 0x3F,
               rd(0x01C));
        return (id == 0x56354841u && integ == 0x4C4E4531u) ? 0 : 6;
    }
    if (!strcmp(c, "claim")) {
        wr(R_OWNER, 1);
        if ((rd(R_OWNER) & 1) == 0) { fprintf(stderr, "claim refused (NPU or host DMA busy)\n"); return 3; }
        puts("owner LINUX"); return 0;
    }
    if (!strcmp(c, "release")) { wr(R_OWNER, 0); puts("owner HOST"); return 0; }
    if (!strcmp(c, "run")) {
        uint32_t desc = argc > 2 ? strtoul(argv[2], 0, 0) : 0x00100000u, first = argc > 3 ? strtoul(argv[3], 0, 0) : 0,
                 stop = argc > 4 ? strtoul(argv[4], 0, 0) : 0xFFFFu, ms = argc > 5 ? strtoul(argv[5], 0, 0) : 10000;
        int e = need_owner(); if (e) return e;
        if (rd(R_NSTAT) & 1) { fprintf(stderr, "NPU busy\n"); return 3; }
        wr(R_CLEAR, 1);
        wr(R_DESC, desc); wr(R_FIRST, first); wr(R_STOP, stop);
        if (rd(R_DESC) != desc) { fprintf(stderr, "DESC write not taken\n"); return 3; }
        double t0 = now_ms();
        wr(R_CTRL, 1);
        uint32_t ns;
        while (!((ns = rd(R_NSTAT)) & 2)) if (now_ms() - t0 > ms) { fprintf(stderr, "timeout, layer %u\n", rd(R_LAYER)); return 5; }
        double t1 = now_ms();
        uint32_t st = rd(R_STATUS), err = (ns >> 8) & 0xFF;
        printf("done layer %u cycles %u (%.2f ms @93.75MHz) wall %.2f ms err %02x dma %u%u\n", rd(R_LAYER), rd(R_CYCLES),
               rd(R_CYCLES) / 93750.0, t1 - t0, err, (st >> 2) & 1, (st >> 3) & 1);
        return (err || (st & 0xC)) ? 4 : 0;
    }
    if (!strcmp(c, "perf") && argc > 2) {
        uint32_t l = strtoul(argv[2], 0, 0);
        printf("layer %u:", l);
        for (int w = 0; w < 8; w++) printf(" %u", rd(R_PERF + (l * 8 + w) * 4));
        putchar('\n'); return 0;
    }
    if (!strcmp(c, "crc") && argc > 3) {
        uint32_t a = strtoul(argv[2], 0, 0), n = strtoul(argv[3], 0, 0);
        printf("%08x\n", crc32_(win(a, n), n)); return 0;
    }
    if (!strcmp(c, "load") && argc > 3) {
        uint32_t a = strtoul(argv[2], 0, 0);
        FILE *f = fopen(argv[3], "rb"); if (!f) { perror(argv[3]); return 1; }
        fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
        uint8_t *b = malloc(n); if (fread(b, 1, n, f) != (size_t)n) { perror("read"); return 1; }
        volatile uint32_t *d = (volatile uint32_t *)win(a, n);
        for (long i = 0; i < n; i += 4) { uint32_t w = 0; memcpy(&w, b + i, n - i < 4 ? n - i : 4); d[i / 4] = w; }
        __sync_synchronize();
        printf("loaded %ld bytes crc %08x\n", n, crc32_((volatile uint8_t *)d, n)); return 0;
    }
    if (!strcmp(c, "save") && argc > 4) {
        uint32_t a = strtoul(argv[2], 0, 0), n = strtoul(argv[3], 0, 0);
        volatile uint32_t *s = (volatile uint32_t *)win(a, n);
        FILE *f = fopen(argv[4], "wb"); if (!f) { perror(argv[4]); return 1; }
        for (uint32_t i = 0; i < n; i += 4) { uint32_t w = s[i / 4]; fwrite(&w, 1, n - i < 4 ? n - i : 4, f); }
        fclose(f); return 0;
    }
    if (!strcmp(c, "memtest")) {
        uint32_t a = argc > 2 ? strtoul(argv[2], 0, 0) : 0x0F000000u, n = argc > 3 ? strtoul(argv[3], 0, 0) : 0x100000u;
        volatile uint32_t *p = (volatile uint32_t *)win(a, n);
        for (int pass = 0; pass < 2; pass++) {
            for (uint32_t i = 0; i < n / 4; i++) p[i] = pass ? ~(i * 0x9E3779B9u) : i * 0x9E3779B9u ^ a;
            __sync_synchronize();
            for (uint32_t i = 0; i < n / 4; i++) {
                uint32_t exp = pass ? ~(i * 0x9E3779B9u) : i * 0x9E3779B9u ^ a;
                if (p[i] != exp) { printf("memtest FAIL at %08x got %08x exp %08x\n", a + 4 * i, p[i], exp); return 6; }
            }
        }
        printf("memtest PASS %u bytes at NPU %08x (CPU %08x)\n", n, a, WIN_BASE + a); return 0;
    }
    if (!strcmp(c, "watch")) return watch(argc > 2 ? atoi(argv[2]) : 0);
    if (!strcmp(c, "detect")) {
        float thr = argc > 2 ? strtof(argv[2], 0) : 0.3f, ratio = argc > 3 ? strtof(argv[3], 0) : 1.0f;
        return detect(thr > 0 ? thr : 0.3f, ratio > 0 ? ratio : 1.0f, !(argc > 4 && !strcmp(argv[4], "norun")));
    }
    fprintf(stderr, "bad command\n"); return 1;
}
