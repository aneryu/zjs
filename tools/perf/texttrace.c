// LD_PRELOAD=texttrace.so TEXTTRACE_OUT=file: the exact set of 4 KiB pages of
// the executable's text (r-xp) that a run executes or reads.
//
// The kernel maps 64 KiB around every file fault, so smaps cannot say which
// code pages a run needs. This protects the whole text mapping and opens one
// page per fault. The file gets "start_hex length_hex", then one page index
// per line in first-touch order. Used by text_order.py.
#define _GNU_SOURCE
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>

static unsigned long text_lo, text_hi;
static unsigned *order;
static unsigned count;
static unsigned char *seen;

extern int __sigaction(int, const struct sigaction *, struct sigaction *);

static void on_fault(int sig, siginfo_t *info, void *ctx) {
    (void)ctx;
    unsigned long addr = (unsigned long)info->si_addr;
    if (addr >= text_lo && addr < text_hi) {
        unsigned long page = (addr - text_lo) >> 12;
        if (!seen[page]) {
            seen[page] = 1;
            order[count++] = (unsigned)page;
        }
        mprotect((void *)(text_lo + (page << 12)), 4096, PROT_READ | PROT_EXEC);
        return;
    }
    signal(sig, SIG_DFL);
}

// The program's own SIGSEGV handler would replace this one.
int sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
    if (sig == SIGSEGV && text_lo) {
        if (old) memset(old, 0, sizeof *old);
        return 0;
    }
    return __sigaction(sig, act, old);
}

__attribute__((constructor)) static void start(void) {
    char exe[4096];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n <= 0) return;
    exe[n] = 0;
    FILE *maps = fopen("/proc/self/maps", "r");
    if (!maps) return;
    char line[8192];
    unsigned long lo = 0, hi = 0;
    while (fgets(line, sizeof line, maps)) {
        unsigned long a, b;
        char perms[8];
        if (sscanf(line, "%lx-%lx %7s", &a, &b, perms) != 3) continue;
        if (strcmp(perms, "r-xp") == 0 && strstr(line, exe)) {
            lo = a;
            hi = b;
            break;
        }
    }
    fclose(maps);
    if (!lo) return;
    unsigned long pages = (hi - lo) >> 12;
    order = calloc(pages, sizeof *order);
    seen = calloc(pages, 1);
    if (!order || !seen) return;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_fault;
    sa.sa_flags = SA_SIGINFO | SA_NODEFER;
    __sigaction(SIGSEGV, &sa, 0);
    text_lo = lo;
    text_hi = hi;
    mprotect((void *)lo, hi - lo, PROT_NONE);
}

__attribute__((destructor)) static void finish(void) {
    const char *out = getenv("TEXTTRACE_OUT");
    if (!out || !text_lo) return;
    mprotect((void *)text_lo, text_hi - text_lo, PROT_READ | PROT_EXEC);
    FILE *f = fopen(out, "w");
    if (!f) return;
    fprintf(f, "%lx %lx\n", text_lo, text_hi - text_lo);
    for (unsigned i = 0; i < count; i++) fprintf(f, "%u\n", order[i]);
    fclose(f);
}
