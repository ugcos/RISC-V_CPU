/* MMU acceptance program for the riscvcpu Sv32 Linux. Each check prints "MMUTEST <name> PASS|FAIL ...";
 * the last line is "MMUTEST ALL PASS" only if every check passed. Exit status 0 iff all passed. */
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

int mmut_lib_add(int a, int b);

static int failures;
static sigjmp_buf fault_jmp;
static volatile int fault_code;
static volatile void *fault_addr;

static void report(const char *name, int ok, const char *detail)
{
    printf("MMUTEST %s %s %s\n", name, ok ? "PASS" : "FAIL", detail);
    if (!ok)
        failures++;
}

static void on_segv(int sig, siginfo_t *si, void *uc)
{
    (void)sig; (void)uc;
    fault_code = si->si_code;
    fault_addr = si->si_addr;
    siglongjmp(fault_jmp, 1);
}

/* Store to p; returns the SIGSEGV si_code, or 0 if the store completed. */
static int try_store(volatile int *p)
{
    fault_code = 0;
    fault_addr = 0;
    if (sigsetjmp(fault_jmp, 1) == 0) {
        *p = 0x5a5a5a5a;
        return 0;
    }
    return fault_code;
}

static int try_load(volatile int *p)
{
    fault_code = 0;
    if (sigsetjmp(fault_jmp, 1) == 0) {
        (void)*p;
        return 0;
    }
    return fault_code;
}

int main(void)
{
    char detail[128];
    long page = sysconf(_SC_PAGESIZE);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_segv;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGSEGV, &sa, NULL);

    snprintf(detail, sizeof detail, "page=%ld", page);
    report("pagesize", page == 4096, detail);

    /* fork + copy-on-write: the child's write must not be visible to the parent. */
    static volatile int cow = 1;
    pid_t pid = fork();
    if (pid == 0) {
        cow = 2;
        _exit(cow == 2 ? 42 : 1);
    }
    int st = 0;
    waitpid(pid, &st, 0);
    snprintf(detail, sizeof detail, "child_exit=%d parent_value=%d", WIFEXITED(st) ? WEXITSTATUS(st) : -1, cow);
    report("fork_cow", pid > 0 && WIFEXITED(st) && WEXITSTATUS(st) == 42 && cow == 1, detail);

    /* anonymous mmap across several pages */
    size_t n = 4 * (size_t)page;
    unsigned char *a = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    int ok = a != MAP_FAILED;
    if (ok) {
        for (size_t i = 0; i < n; i++) a[i] = (unsigned char)(i * 7);
        for (size_t i = 0; i < n; i++) if (a[i] != (unsigned char)(i * 7)) ok = 0;
    }
    snprintf(detail, sizeof detail, "addr=%p", (void *)a);
    report("mmap_anon", ok, detail);

    /* mprotect read-only: the store faults with SEGV_ACCERR at the right address, the load still works */
    ok = 0;
    if (a != MAP_FAILED && mprotect(a + page, page, PROT_READ) == 0) {
        int code = try_store((volatile int *)(a + page + 8));
        int addr_ok = fault_addr == (void *)(a + page + 8);
        int lcode = try_load((volatile int *)(a + page + 8));
        snprintf(detail, sizeof detail, "store_code=%d addr_ok=%d load_code=%d", code, addr_ok, lcode);
        ok = code == SEGV_ACCERR && addr_ok && lcode == 0;
    } else snprintf(detail, sizeof detail, "mprotect failed");
    report("mprotect_ro", ok, detail);

    /* PROT_NONE: the load faults too */
    ok = 0;
    if (a != MAP_FAILED && mprotect(a + 2 * page, page, PROT_NONE) == 0) {
        int code = try_load((volatile int *)(a + 2 * page));
        snprintf(detail, sizeof detail, "load_code=%d", code);
        ok = code == SEGV_ACCERR;
    }
    report("mprotect_none", ok, detail);

    /* unmapped address */
    if (a != MAP_FAILED) munmap(a, n);
    int code = try_load((volatile int *)(a + 8));
    snprintf(detail, sizeof detail, "load_code=%d", code);
    report("unmapped", code == SEGV_MAPERR, detail);

    /* shared file mapping: a store through the mapping is visible to read() */
    ok = 0;
    int fd = open("/tmp/mmutest.dat", O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd >= 0 && ftruncate(fd, page) == 0) {
        char *f = mmap(NULL, page, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (f != MAP_FAILED) {
            strcpy(f + 100, "riscvcpu-sv32");
            msync(f, page, MS_SYNC);
            char buf[16] = {0};
            pread(fd, buf, 13, 100);
            ok = strcmp(buf, "riscvcpu-sv32") == 0;
            munmap(f, page);
        }
        close(fd);
        unlink("/tmp/mmutest.dat");
    }
    report("mmap_shared_file", ok, "");

    /* execve in a child */
    pid = fork();
    if (pid == 0) {
        execl("/bin/sh", "sh", "-c", "exit 7", (char *)NULL);
        _exit(1);
    }
    waitpid(pid, &st, 0);
    snprintf(detail, sizeof detail, "status=%d", WIFEXITED(st) ? WEXITSTATUS(st) : -1);
    report("execve", WIFEXITED(st) && WEXITSTATUS(st) == 7, detail);

    /* shared library call */
    int r = mmut_lib_add(20, 22);
    snprintf(detail, sizeof detail, "result=%d", r);
    report("shared_lib", r == 1042, detail);

    printf("MMUTEST ALL %s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures ? 1 : 0;
}
