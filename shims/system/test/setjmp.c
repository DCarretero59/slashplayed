// Fast setjmp/longjmp in libspSystem on the Mac: proves setjmp skips the signal-mask/altstack syscalls
// (fails without the shim), preserves callee-saved integer/FP registers, handles val==0, nested jumps,
// cross-variant buffers, multiple threads, leaves sigsetjmp/siglongjmp untouched, and restores both the
// pre-signal mask and SS_ONSTACK when longjmp exits a signal handler. Built against shims/system/build.sh:
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -O1 shims/system/test/setjmp.c <dir>/libspSystem.dylib <dir>/libspdl.dylib -o <dir>/setjmp
//   <dir>/setjmp    # exits 1 with a line on stdout on a failure
#include <dlfcn.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)

// Clobbers callee-saved integer (x19-x28) and FP (d8-d15) registers before calling longjmp, so any
// register not saved/restored by setjmp/longjmp comes back corrupted.
static __attribute__((noinline, noreturn)) void clobber_and_longjmp(jmp_buf env, int val, bool use_underscore) {
    __asm__ volatile(
        "mov x19, #0x1111\n" "mov x20, #0x2222\n" "mov x21, #0x3333\n" "mov x22, #0x4444\n"
        "mov x23, #0x5555\n" "mov x24, #0x6666\n" "mov x25, #0x7777\n" "mov x26, #0x8888\n"
        "mov x27, #0x9999\n" "mov x28, #0xaaaa\n"
        "fmov d8, #1.0\n"  "fmov d9, #2.0\n"  "fmov d10, #3.0\n" "fmov d11, #4.0\n"
        "fmov d12, #5.0\n" "fmov d13, #6.0\n" "fmov d14, #7.0\n" "fmov d15, #8.0\n"
        : : : "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28",
              "d8", "d9", "d10", "d11", "d12", "d13", "d14", "d15"
    );
    if (use_underscore) _longjmp(env, val);
    longjmp(env, val);
}

static __attribute__((noinline)) bool test_registers_and_values(int send_val, int expect_val,
                                                                bool set_underscore, bool jmp_underscore) {
    jmp_buf env;
    // Keep live values across setjmp in callee-saved registers (volatile locals prevent folding,
    // while register-pinned locals force x19-x24 and d8-d13 to be live across the call).
    register uint64_t r19 __asm__("x19") = 0x1010101010101019ULL;
    register uint64_t r20 __asm__("x20") = 0x2020202020202020ULL;
    register uint64_t r21 __asm__("x21") = 0x3030303030303021ULL;
    register uint64_t r22 __asm__("x22") = 0x4040404040404022ULL;
    register uint64_t r23 __asm__("x23") = 0x5050505050505023ULL;
    register uint64_t r24 __asm__("x24") = 0x6060606060606024ULL;
    register double f8 __asm__("d8") = 123.5;
    register double f9 __asm__("d9") = -456.25;
    register double f10 __asm__("d10") = 789.125;
    register double f11 __asm__("d11") = -0.0625;
    __asm__ volatile("" : "+r"(r19), "+r"(r20), "+r"(r21), "+r"(r22), "+r"(r23), "+r"(r24),
                          "+w"(f8), "+w"(f9), "+w"(f10), "+w"(f11));

    int r = set_underscore ? _setjmp(env) : setjmp(env);
    if (r == 0) clobber_and_longjmp(env, send_val, jmp_underscore);

    __asm__ volatile("" : "+r"(r19), "+r"(r20), "+r"(r21), "+r"(r22), "+r"(r23), "+r"(r24),
                          "+w"(f8), "+w"(f9), "+w"(f10), "+w"(f11));
    return r == expect_val &&
           r19 == 0x1010101010101019ULL && r20 == 0x2020202020202020ULL &&
           r21 == 0x3030303030303021ULL && r22 == 0x4040404040404022ULL &&
           r23 == 0x5050505050505023ULL && r24 == 0x6060606060606024ULL &&
           f8 == 123.5 && f9 == -456.25 && f10 == 789.125 && f11 == -0.0625;
}

static __attribute__((noinline)) void jump_inner(jmp_buf inner, int v) { longjmp(inner, v); }
static __attribute__((noinline)) void jump_outer(jmp_buf outer, int v) { longjmp(outer, v); }

static void test_nested(void) {
    jmp_buf outer, inner;
    volatile int step = 0;
    int ro = setjmp(outer);
    if (ro == 0) {
        step = 1;
        int ri = setjmp(inner);
        if (ri == 0) {
            step = 2;
            jump_inner(inner, 11);
        }
        CHECK(ri == 11 && step == 2, "nested inner longjmp returned %d", ri);
        step = 3;
        jump_outer(outer, 22);
    }
    CHECK(ro == 22 && step == 3, "nested outer longjmp returned %d", ro);
}

static void *thread_worker(void *arg) {
    int id = (int)(intptr_t)arg;
    for (int i = 0; i < 5000; i++) {
        int v = (i % 17 == 0) ? 0 : (id * 100 + (i % 17));
        int expect = v ? v : 1;
        if (!test_registers_and_values(v, expect, false, false)) return (void *)1;
    }
    return NULL;
}

// Signal-handler longjmp state
static jmp_buf sig_env;
static volatile int sig_val = 99;
static volatile int sig_hits = 0;
static volatile int sig_saw_onstack = 0;

static void onstack_siginfo_handler(int sig, siginfo_t *si, void *ctx) {
    (void)sig; (void)si; (void)ctx;
    sig_hits++;
    stack_t cur;
    if (sigaltstack(NULL, &cur) == 0 && (cur.ss_flags & SS_ONSTACK)) sig_saw_onstack = 1;
    longjmp(sig_env, sig_val);
}

static void plain_signal_handler(int sig) {
    (void)sig;
    sig_hits++;
    longjmp(sig_env, 7);
}

static void noop_handler(int sig) {
    (void)sig;
    sig_hits++;
}

int main(void) {
    alarm(30);

    // 1. Symbols: setjmp/longjmp are overridden by libspSystem; sigsetjmp/siglongjmp stay platform's.
    void *plat = dlopen("/usr/lib/system/libsystem_platform.dylib", RTLD_NOLOAD | RTLD_LAZY);
    CHECK(plat != NULL, "libsystem_platform loaded");
    CHECK((void *)setjmp != dlsym(plat, "setjmp"), "setjmp comes from libspSystem, not libsystem_platform");
    CHECK((void *)longjmp != dlsym(plat, "longjmp"), "longjmp comes from libspSystem, not libsystem_platform");
    CHECK((void *)sigsetjmp == dlsym(plat, "sigsetjmp"), "sigsetjmp stays libsystem_platform's");
    CHECK((void *)siglongjmp == dlsym(plat, "siglongjmp"), "siglongjmp stays libsystem_platform's");

    // 2. No signal-mask/altstack syscalls on setjmp (fails without the shim):
    //    a) jmp_buf's signal slots (int[44], int[47]) stay untouched by setjmp.
    jmp_buf probe;
    memset(probe, 0x5a, sizeof probe);
    int pr = setjmp(probe);
    CHECK(pr == 0 && probe[44] == 0x5a5a5a5a && probe[47] == 0x5a5a5a5a,
          "setjmp leaves signal slots untouched (no sigprocmask/sigaltstack)");

    //    b) Normal setjmp/longjmp does not restore a signal mask changed in between.
    sigset_t usr1, cur;
    sigemptyset(&usr1);
    sigaddset(&usr1, SIGUSR1);
    sigprocmask(SIG_UNBLOCK, &usr1, NULL);
    jmp_buf mask_env;
    if (setjmp(mask_env) == 0) {
        sigprocmask(SIG_BLOCK, &usr1, NULL);
        longjmp(mask_env, 1);
    }
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(sigismember(&cur, SIGUSR1) == 1, "normal setjmp/longjmp does not touch signal mask");
    sigprocmask(SIG_UNBLOCK, &usr1, NULL);

    // 3. sigsetjmp/siglongjmp still save/restore the signal mask when savemask != 0.
    sigjmp_buf senv;
    if (sigsetjmp(senv, 1) == 0) {
        sigprocmask(SIG_BLOCK, &usr1, NULL);
        siglongjmp(senv, 1);
    }
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(sigismember(&cur, SIGUSR1) == 0, "sigsetjmp(1)/siglongjmp still restores signal mask");

    // 4. Return values (including 0 -> 1, negative) and callee-saved integer + FP registers.
    CHECK(test_registers_and_values(0, 1, false, false), "longjmp(0) returns 1 and preserves x19-x24, d8-d11");
    CHECK(test_registers_and_values(1, 1, false, false), "longjmp(1) returns 1 and preserves registers");
    CHECK(test_registers_and_values(-7, -7, false, false), "longjmp(-7) returns -7 and preserves registers");
    CHECK(test_registers_and_values(42, 42, false, false), "longjmp(42) returns 42 and preserves registers");

    // 5. Cross-variant compatibility (buffer made by one variant, jumped by the other).
    CHECK(test_registers_and_values(13, 13, false, true), "setjmp -> _longjmp compatible");
    CHECK(test_registers_and_values(17, 17, true, false), "_setjmp -> longjmp compatible");

    // 6. Nested jumps.
    test_nested();

    // 7. Concurrent threads.
    pthread_t th[4];
    for (int i = 0; i < 4; i++) CHECK(pthread_create(&th[i], NULL, thread_worker, (void *)(intptr_t)(i + 1)) == 0, "thread %d started", i);
    for (int i = 0; i < 4; i++) {
        void *res = NULL;
        CHECK(pthread_join(th[i], &res) == 0 && res == NULL, "thread %d passed 5000 jumps", i);
    }

    // 8. longjmp out of an SA_ONSTACK signal handler restores both pre-signal mask and SS_ONSTACK.
    char *alt = malloc(SIGSTKSZ);
    CHECK(alt != NULL, "altstack allocated");
    stack_t ss = {.ss_sp = alt, .ss_size = SIGSTKSZ, .ss_flags = 0};
    CHECK(sigaltstack(&ss, NULL) == 0, "sigaltstack installed");

    // Block SIGUSR2 before setjmp so we prove the pre-signal mask is restored (not wiped to 0).
    sigset_t usr2;
    sigemptyset(&usr2);
    sigaddset(&usr2, SIGUSR2);
    sigprocmask(SIG_BLOCK, &usr2, NULL);

    struct sigaction sa = {.sa_sigaction = onstack_siginfo_handler, .sa_flags = SA_SIGINFO | SA_ONSTACK};
    sigemptyset(&sa.sa_mask);
    CHECK(sigaction(SIGUSR1, &sa, NULL) == 0, "sigaction(SA_ONSTACK) installed");

    // Querying old sigaction returns the client's handler, not our trampoline.
    struct sigaction queried = {0};
    CHECK(sigaction(SIGUSR1, NULL, &queried) == 0 && queried.sa_sigaction == onstack_siginfo_handler,
          "sigaction query returns original handler");

    // First jump out of SA_ONSTACK handler (val = 99).
    sig_hits = 0;
    sig_saw_onstack = 0;
    sig_val = 99;
    int r1 = setjmp(sig_env);
    if (r1 == 0) raise(SIGUSR1);
    stack_t after;
    CHECK(sigaltstack(NULL, &after) == 0, "sigaltstack queried");
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(r1 == 99 && sig_hits == 1 && sig_saw_onstack == 1 &&
          (after.ss_flags & SS_ONSTACK) == 0 &&
          sigismember(&cur, SIGUSR1) == 0 && sigismember(&cur, SIGUSR2) == 1,
          "longjmp out of SA_ONSTACK handler restored mask and cleared SS_ONSTACK (r=%d)", r1);

    // Second delivery proves SIGUSR1 wasn't left blocked and altstack still works (val = 0 -> 1).
    sig_saw_onstack = 0;
    sig_val = 0;
    int r2 = setjmp(sig_env);
    if (r2 == 0) raise(SIGUSR1);
    CHECK(sigaltstack(NULL, &after) == 0, "sigaltstack queried after 2nd jump");
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(r2 == 1 && sig_hits == 2 && sig_saw_onstack == 1 &&
          (after.ss_flags & SS_ONSTACK) == 0 &&
          sigismember(&cur, SIGUSR1) == 0 && sigismember(&cur, SIGUSR2) == 1,
          "second SA_ONSTACK delivery + longjmp(0)->1 works");

    // 9. signal() wrapper + longjmp out of handler.
    CHECK(signal(SIGUSR1, plain_signal_handler) != SIG_ERR, "signal() installed");
    int r3 = setjmp(sig_env);
    if (r3 == 0) raise(SIGUSR1);
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(r3 == 7 && sigismember(&cur, SIGUSR1) == 0 && sigismember(&cur, SIGUSR2) == 1,
          "longjmp out of signal() handler restored mask");

    // 10. Normal return from signal handler resets depth so later normal longjmp stays fast/no-mask.
    CHECK(signal(SIGUSR1, noop_handler) != SIG_ERR, "noop handler installed");
    int prev_hits = sig_hits;
    raise(SIGUSR1);
    CHECK(sig_hits == prev_hits + 1, "noop signal handler returned normally");
    if (setjmp(mask_env) == 0) {
        sigprocmask(SIG_BLOCK, &usr1, NULL);
        longjmp(mask_env, 1);
    }
    sigprocmask(SIG_SETMASK, NULL, &cur);
    CHECK(sigismember(&cur, SIGUSR1) == 1, "normal longjmp after handler return does not touch mask");

    sigprocmask(SIG_UNBLOCK, &usr1, NULL);
    sigprocmask(SIG_UNBLOCK, &usr2, NULL);
    free(alt);
    return 0;
}
