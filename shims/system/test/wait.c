// SP_WAIT_REPORT (../spwait.h) on the Mac, with threads of our own. Built and run by WaitReportTests:
//   clang -arch arm64 -O1 shims/system/test/wait.c -o wait && ./wait    # exits 1 with a line on a failure
//   ./wait busy    # the same pool with cores to spare and with none
//   ./wait cost [slow]    # what counting adds to a call, a kernel call by itself beside it; compared in turns
#include <stdlib.h>
#include <unistd.h>
#include "../spwait.h"

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)

static char said[4096];
static void say(const char *line) { strlcpy(said, line, sizeof said); }
static uint64_t total(int what) {
    uint64_t n = 0;
    for (int i = 0; i < SPW_THREADS; i++) n += spw_threads[i].n[what];
    return n;
}

// The wrapper's answer and errno beside the kernel's, for every operation and flag, known or not, that can't block for good.
static union { _Atomic uint32_t half; _Atomic uint64_t whole; } words;  // room for the 64-bit operations too
#define word words.half
static _Atomic uint64_t wide;
static void answers(void) {
    word = 5, wide = 5;  // written, or the kernel can't read them (EFAULT)
    static const uint32_t flags[] = {0, 0x100, 0x200, 0x300, 0x10000, 0x20000, 0x40000, 0x1000000, 0x1000100, 0x1010000, 0x2000000};
    void *where[] = {(void *)&word, (void *)&wide, (char *)&word + 1, NULL};
    int calls = 0, differ = 0;
    for (uint32_t op = 0; op < 16; op++)
        for (size_t f = 0; f < sizeof flags / sizeof *flags; f++)
            for (size_t w = 0; w < sizeof where / sizeof *where; w++)
                for (uint64_t value = 5; value <= 6; value++) {
                    // 2 and 4 are unfair locks: their value is the owner's port, so 5 and 6 are only refused or time out.
                    uint32_t o = op | flags[f];
                    errno = 77;
                    int r = __ulock_wait(o, where[w], value, 50), e = errno;
                    errno = 77;
                    int r2 = sp_ulock_wait(o, where[w], value, 50), e2 = errno;
                    differ += r != r2 || e != e2;
                    errno = 77;
                    r = __ulock_wake(o, where[w], value), e = errno;
                    errno = 77;
                    r2 = sp_ulock_wake(o, where[w], value), e2 = errno;
                    differ += r != r2 || e != e2;
                    calls += 2;
                }
    CHECK(!differ, "%d calls answered as the kernel does, %d not", calls, differ);
}

static _Atomic int asleep, left_sum;
static void *sleeper(void *name) {
    if (name) pthread_setname_np(name);
    asleep++;
    int r = sp_ulock_wait(SPW_COMPARE, (void *)&word, 5, 0);
    left_sum += r;  // how many are still waiting, the kernel says
    return NULL;
}

// Known calls by main and by two "High" workers, and the line that comes of them.
static void counts(void) {
    CHECK(sp_wait_symbol("___ulock_wait") == (void *)sp_ulock_wait && sp_wait_symbol("___ulock_wake") == (void *)sp_ulock_wake &&
          !sp_wait_symbol("___ulock_wait2") && !sp_wait_symbol("_pthread_cond_wait"), "the two imports, and no others");
    sp_wait_report(1, say);  // the calls so far
    word = 5;
    uint64_t failed = total(SPW_FAILED), changed = total(SPW_CALLS + SPW_CHANGED);
    // A call the machine held up for SPW_SLEEP_NS counts as a wait, as it should, and a virtual Mac holds up a few of
    // 300: timed here too, so only as many as were late may be missing.
    int late = 0;
    for (int i = 0; i < 300; i++) {
        uint64_t start = spw_now();
        sp_ulock_wait(SPW_COMPARE, (void *)&word, 6, 0);
        late += spw_now() - start >= SPW_SLEEP_NS;
    }
    for (int i = 0; i < 100; i++) sp_ulock_wait(SPW_COMPARE | SPW_NO_ERRNO, (void *)&word, 5, 300);
    for (int i = 0; i < 600; i++) sp_ulock_wake(SPW_COMPARE | (i % 2 ? SPW_NO_ERRNO : 0), (void *)&word, 0);
    pthread_t t[2];
    for (int i = 0; i < 2; i++) pthread_create(&t[i], NULL, sleeper, i ? "ThreadPool High 1" : "ThreadPool High 0");
    while (asleep < 2) usleep(1000);
    usleep(100000);
    for (int i = 0; i < 200; i++) if (sp_ulock_wake(SPW_COMPARE | SPW_WAKE_ALL, (void *)&word, 0) == 0) break;
    for (int i = 0; i < 2; i++) pthread_join(t[i], NULL);
    CHECK(left_sum == 1, "a woken wait says how many still wait");
    CHECK(total(SPW_FAILED) == failed, "a timeout and a wake for nobody aren't failures");
    changed = total(SPW_CALLS + SPW_CHANGED) - changed;
    CHECK(changed <= 300 && changed + late >= 300, "%llu of 300 calls found the value changed, %d late", changed, late);
    sp_wait_report(100, say);
    puts(said);
    // 75% changed and 100% timed out, when none was late.
    char waits[64], wakes[96];
    snprintf(waits, sizeof waits, "| main x1: 4.0 waits (%.0f%% changed; ", changed / 4.0);
    snprintf(wakes, sizeof wakes, "%.0f%% timed out), 6.0 wakes (100%% nobody, 0%% all), cpu ", 100 * 100.0 / (400 - changed));
    CHECK(strstr(said, waits), "main's waits");
    CHECK(strstr(said, wakes) && strstr(said, "wake -, nobody 0."), "main's timeouts and wakes");
    CHECK(strstr(said, "| High x2: 0.0 waits (0% changed; 0/0/0/0/0/0/100%, 0% timed out), 0.0 wakes"), "the workers', by name");
    CHECK(strstr(said, "| rest: none"), "nobody else's");
    CHECK(strlen(said) < 1000, "%zu characters: a log line's length", strlen(said));
    sp_wait_report(100, say);
    CHECK(strstr(said, "| main: none | High: none | rest: none"), "each window begins at none");
    for (int i = 0; i < 50; i++) sp_ulock_wake(SPW_COMPARE, (void *)&word, 0);
    sp_wait_report(0, say);
    sp_wait_report(100, say);
    CHECK(strstr(said, "| main: none"), "a window without frames isn't added to the next");
}

// Semaphores made of nothing but the two calls, as the client's might be: jobs handed out, and each one answered.
typedef struct { _Atomic uint32_t n; char pad[124]; } gate;
static gate work, done;
static _Atomic bool stop;
static _Atomic uint64_t waits, wakes, jobs;
static void down(gate *g) {
    for (;;) {
        uint32_t n = g->n;
        while (n) if (atomic_compare_exchange_weak(&g->n, &n, n - 1)) return;
        waits++;
        int r = sp_ulock_wait(SPW_COMPARE | SPW_NO_ERRNO, (void *)&g->n, 0, 0);
        if (r < 0 && r != -EINTR && r != -EFAULT) CHECK(false, "a wait answered %d", r);
    }
}
static void up(gate *g) {
    g->n++;
    wakes++;
    int r = sp_ulock_wake(SPW_COMPARE | SPW_NO_ERRNO, (void *)&g->n, 0);
    if (r < 0 && r != -ENOENT) CHECK(false, "a wake answered %d", r);
}
static void *worker(void *name) {
    pthread_setname_np(name);
    for (;;) {
        down(&work);
        if (stop) return NULL;
        jobs++;
        up(&done);
    }
}
static void pool(int threads, int rounds) {
    pthread_t t[32];
    stop = false, waits = wakes = jobs = 0;
    sp_wait_report(0, say);
    uint64_t before[2] = {total(SPW_CALLS + SPW_SLEPT) + total(SPW_CALLS + SPW_CHANGED), total(SPW_CALLS + SPW_WOKE) + total(SPW_CALLS + SPW_NOBODY)};
    for (int i = 0; i < threads; i++) pthread_create(&t[i], NULL, worker, "ThreadPool High x");
    for (int r = 0; r < rounds; r++) {
        for (int i = 0; i < 16; i++) up(&work);
        for (int i = 0; i < 16; i++) down(&done);
    }
    stop = true;
    for (int i = 0; i < threads; i++) up(&work);
    for (int i = 0; i < threads; i++) pthread_join(t[i], NULL);
    CHECK(jobs == 16ull * rounds, "%d threads, %llu jobs, none lost", threads, jobs);
    CHECK(total(SPW_CALLS + SPW_SLEPT) + total(SPW_CALLS + SPW_CHANGED) - before[0] == waits &&
          total(SPW_CALLS + SPW_WOKE) + total(SPW_CALLS + SPW_NOBODY) - before[1] == wakes, "%llu waits and %llu wakes, all counted", waits, wakes);
    sp_wait_report(rounds, say);
    puts(said);
    CHECK(strstr(said, "woken to running "), "how long the woken ones waited to run");
}

// More threads than there are blocks: the call is the kernel's, and the line says so.
static void *one_wake(void *unused) {
    errno = 77;
    int r = sp_ulock_wake(SPW_COMPARE, (void *)&word, 0);
    return (void *)(intptr_t)(r == -1 && errno == ENOENT ? 0 : 1);
}
static void many(void) {
    int wrong = 0;
    for (int i = 0; i < SPW_THREADS + 20; i++) {
        pthread_t t;
        void *bad;
        pthread_create(&t, NULL, one_wake, NULL);
        pthread_join(t, &bad);
        wrong += bad != NULL;
    }
    sp_wait_report(1, say);
    CHECK(!wrong && strstr(said, " threads not counted"), "threads past the last block: %s", strrchr(said, '|'));
}

static int order(const void *a, const void *b) { return *(double *)a < *(double *)b ? -1 : *(double *)a > *(double *)b; }
#define ROUNDS 21
static void cost(void) {
    word = 5;
    static double ns[4][ROUNDS];
    enum { N = 200000 };
    for (int r = 0; r < ROUNDS; r++)
        for (int k = 0; k < 4; k++) {
            uint64_t t = spw_cpu();
            for (int i = 0; i < N; i++)
                switch (k) {
                case 0: __ulock_wake(SPW_COMPARE, (void *)&word, 0); break;
                case 1: sp_ulock_wake(SPW_COMPARE, (void *)&word, 0); break;
                case 2: __ulock_wait(SPW_COMPARE, (void *)&word, 6, 0); break;
                case 3: sp_ulock_wait(SPW_COMPARE, (void *)&word, 6, 0); break;
                }
            ns[k][r] = (double)(spw_cpu() - t) / N;
        }
    static const char *const what[] = {"wake for nobody", "  counted", "wait on a changed value", "  counted"};
    for (int k = 0; k < 4; k++) {
        qsort(ns[k], ROUNDS, sizeof(double), order);
        printf("%-26s %6.1f ns of CPU (%.1f-%.1f, %d rounds)\n", what[k], ns[k][ROUNDS / 2], ns[k][0], ns[k][ROUNDS - 1], ROUNDS);
    }
    sp_wait_report(N, say);
    puts(said);
}

// Every core taken by busy threads the pool gives way to: its waits should take longer to run once woken, and no more CPU.
static void *spin(void *unused) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (uint64_t end = spw_now() + 3000000000; spw_now() < end;) {}
    return unused;
}
static void busy(void) {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    pool(5, 4000);
    pthread_t t[12];
    for (int i = 0; i < 12; i++) pthread_create(&t[i], NULL, spin, NULL);
    usleep(50000);
    pool(5, 100);
}

int main(int argc, char **argv) {
    if (argc > 2) pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);  // "cost slow": on a slow core
    if (argc > 1) return (strcmp(argv[1], "busy") ? cost() : busy()), 0;
    alarm(50);
    answers();
    counts();
    pool(5, 4000);
    pool(24, 2000);
    many();
    return 0;
}
