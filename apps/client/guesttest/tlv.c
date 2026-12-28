// guesttest's thread-locals: the accessor in ../spguest_tlv.S and its half in ../spguest.c, by themselves, so
// the cases a guest can't reach are too: an OS that keeps a thread's values elsewhere, which the load's check must
// notice, and the slow path it then leaves all to. spguest.c is included, not linked, to get at its statics. The toy covers the accessor from a
// real guest. From build.sh mac, plain and under ASan and TSan.
#include <dispatch/dispatch.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// The allocation of a thread's storage, replaced by one that also changes every register a C function may, so
// the slow path's saves are what's tested and not what this macOS's allocator happened to leave alone.
static void trash_registers(void) {
    __asm__ volatile(
        "movi v0.16b, #0xee\n movi v1.16b, #0xee\n movi v2.16b, #0xee\n movi v3.16b, #0xee\n"
        "movi v4.16b, #0xee\n movi v5.16b, #0xee\n movi v6.16b, #0xee\n movi v7.16b, #0xee\n"
        "movi v8.16b, #0xee\n movi v9.16b, #0xee\n movi v10.16b, #0xee\n movi v11.16b, #0xee\n"
        "movi v12.16b, #0xee\n movi v13.16b, #0xee\n movi v14.16b, #0xee\n movi v15.16b, #0xee\n"
        "movi v16.16b, #0xee\n movi v17.16b, #0xee\n movi v18.16b, #0xee\n movi v19.16b, #0xee\n"
        "movi v20.16b, #0xee\n movi v21.16b, #0xee\n movi v22.16b, #0xee\n movi v23.16b, #0xee\n"
        "movi v24.16b, #0xee\n movi v25.16b, #0xee\n movi v26.16b, #0xee\n movi v27.16b, #0xee\n"
        "movi v28.16b, #0xee\n movi v29.16b, #0xee\n movi v30.16b, #0xee\n movi v31.16b, #0xee\n"
        "mov x0, #-1\n mov x1, #-1\n mov x2, #-1\n mov x3, #-1\n mov x4, #-1\n mov x5, #-1\n mov x6, #-1\n mov x7, #-1\n"
        "mov x8, #-1\n mov x9, #-1\n mov x10, #-1\n mov x11, #-1\n mov x12, #-1\n mov x13, #-1\n mov x14, #-1\n"
        "mov x15, #-1\n mov x16, #-1\n mov x17, #-1\n"
        ::: "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16",
        "x17", "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "v16",
        "v17", "v18", "v19", "v20", "v21", "v22", "v23", "v24", "v25", "v26", "v27", "v28", "v29", "v30", "v31");
}
static int trashing_memalign(void **p, size_t align, size_t size) {
    int r = posix_memalign(p, align, size);
    trash_registers();
    return r;
}

// What the load's check asks for the slot's address: the real one, or an OS that moved it.
static uintptr_t (*slot_address)(uint64_t key);
static uintptr_t test_slot_address(uint64_t key) { return slot_address(key); }

#define posix_memalign trashing_memalign
#define spguest_tlv_slot_address test_slot_address
#include "../spguest.c"
#undef spguest_tlv_slot_address
#undef posix_memalign
extern uintptr_t spguest_tlv_slot_address(uint64_t key);
extern uint64_t sp_tlv_changed(void (*accessor)(void), const uint64_t *descriptor, void **storage);  // tlvchanged.S

static int failures;
static void check(bool ok, const char *what) {
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

// Accessors that each change one register (for q0-q31, its upper half), to show the tests would see it: five
// instructions each, in the order of the registers.
__asm__(".text\n.p2align 2\n_changes_x:\n"
        ".irp n, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,19,20,21,22,23,24,25,26,27,28\n stp x29, x30, [sp, #-16]!\n bl _spguest_tlv_bootstrap\n mov x\\n, #0\n ldp x29, x30, [sp], #16\n ret\n .endr\n"
        "_changes_q:\n"
        ".irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31\n stp x29, x30, [sp, #-16]!\n bl _spguest_tlv_bootstrap\n mov v\\n\\().d[1], xzr\n ldp x29, x30, [sp], #16\n ret\n .endr\n");
extern const uint32_t changes_x[], changes_q[];
typedef void (*Accessor)(void);

// Two variables of a pretend image: an int that starts at 5, and one far into the block that starts at 9.
#define BLOCK 4096
#define FAR 4000
static uint64_t near_tlv[3], far_tlv[3];
static int *access_(const uint64_t *d) {
    void *p = NULL;
    uint64_t changed = sp_tlv_changed((Accessor)d[0], d, &p);
    if (!changed) return p;
    printf("     changed registers %#llx\n", (unsigned long long)changed);
    return NULL;
}
static int *near_(void) { return access_(near_tlv); }
static int *far_(void) { return access_(far_tlv); }

static void *on_thread(void *(*f)(void *), void *arg) {
    pthread_t t;
    void *r = NULL;
    if (pthread_create(&t, NULL, f, arg)) abort();
    pthread_join(t, &r);
    return r;
}
static void *first_two(void *unused) {
    (void)unused;
    int *a = near_(), *b = near_(), *c = far_();
    return a && a == b && c && *a == 5 && *c == 9 && !((uintptr_t)a & 63) ? NULL : "x";
}

// As when a guest has just been linked: no key, and `direct` what the load's check said. The first access to
// come makes the key and publishes it.
static void unmade(bool direct) {
    if (tls.key) pthread_key_delete(tls.key);
    atomic_store(&spguest_tlv_slot, 0);
    tls.key = 0;
    tls.once = (pthread_once_t)PTHREAD_ONCE_INIT;
    tls.direct = direct;
}

// Many threads: each has the template's values, its own storage, and keeps both.
#define THREADS 48
static atomic_int gate, bad;
static void *storm(void *arg) {
    int me = (int)(intptr_t)arg;
    atomic_fetch_add(&gate, 1);
    while (atomic_load(&gate) < THREADS) sched_yield();
    int *n = near_(), *f = far_();
    if (!n || !f || *n != 5 || *f != 9) { atomic_fetch_add(&bad, 1); return NULL; }
    *n = me;
    *f = -me;
    for (int i = 0; i < 2000; i++)
        if (near_() != n || far_() != f || *n != me || *f != -me) { atomic_fetch_add(&bad, 1); break; }
    return NULL;
}

// Teardown: two pthread keys whose destructors use a thread-local, one made before the storage's key and one
// after. The first finds the thread's own values, the second, once the storage is freed, the template's again,
// and that is freed in the next round of destructors. (As before the accessor had a fast path.)
static pthread_key_t early_key, late_key;
static atomic_int early_value, late_value;
static int in_destructor(void) {
    int *n = near_();
    if (!n) return -1;
    int v = *n;
    *n = 77;
    return near_() == n && *n == 77 && *far_() == 9 ? v : -2;
}
static void early(void *unused) { (void)unused; atomic_store(&early_value, in_destructor()); *near_() = 60; }
static void late(void *unused) { (void)unused; atomic_store(&late_value, in_destructor()); }
static void *leaves(void *unused) {
    (void)unused;
    *near_() = 60;
    pthread_setspecific(early_key, "x");
    pthread_setspecific(late_key, "x");
    return NULL;
}

// Signals: a handler that uses the thread-locals, landing anywhere in the accessor, or being a thread's first use.
static atomic_bool stop, spinning;
static atomic_int handled;
static void handler(int sig) {
    (void)sig;
    int *n = near_();
    if (!n || (*n != 5 && *n != 8)) atomic_fetch_add(&bad, 1);
    atomic_fetch_add(&handled, 1);
}
static void *interrupted(void *arg) {
    int *n = arg ? near_() : NULL;
    if (n) *n = 8;
    atomic_store(&spinning, true);
    while (!atomic_load(&stop)) if (n && (near_() != n || *far_() != 9)) { atomic_fetch_add(&bad, 1); break; }
    return NULL;
}
static bool signals(bool accessing, int count) {
    pthread_t t;
    atomic_store(&bad, 0);
    atomic_store(&handled, 0);
    atomic_store(&stop, false);
    atomic_store(&spinning, false);
    if (pthread_create(&t, NULL, interrupted, accessing ? "x" : NULL)) abort();
    while (!atomic_load(&spinning)) sched_yield();
    for (int i = 0; i < count; i++) {
        pthread_kill(t, SIGUSR1);
        while (atomic_load(&handled) <= i && !atomic_load(&bad)) sched_yield();
    }
    atomic_store(&stop, true);
    pthread_join(t, NULL);
    return !atomic_load(&bad) && atomic_load(&handled) == count;
}

// Another image's thread-locals, dyld's own: this program's.
static __thread int native_a = 3;
static __thread char native_big[9000];
static void *two_images(void *unused) {
    (void)unused;
    int *n = near_();
    bool ok = native_a == 3 && *n == 5 && !native_big[8999];
    native_a = 30; *n = 50; *far_() = 90; native_big[8999] = 1;
    return ok && native_a == 30 && *near_() == 50 && *far_() == 90 && native_big[8999] == 1 ? NULL : "x";
}

static void *on_queue(void *(*f)(void *)) {  // a libdispatch worker, which pthread_create didn't make
    __block void *r = "x";
    dispatch_group_t g = dispatch_group_create();
    dispatch_group_async(g, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ r = f(NULL); });
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    dispatch_release(g);
    return r;
}

static void run(const char *which, bool direct) {
    printf("%s\n", which);
    int wrong = 0;
    for (int i = 0; i < 1000; i++) wrong += on_thread(first_two, NULL) != NULL;
    check(!wrong, "a thread's first access and later ones change only x0, x16, and x17, on 1000 new threads");
    check(!on_queue(first_two), "and on a libdispatch worker");
    atomic_store(&bad, 0);
    for (int r = 0; r < 40; r++) {
        pthread_t t[THREADS];
        if (r & 1) unmade(direct);  // these threads race to make and publish the key too
        atomic_store(&gate, 0);
        for (intptr_t i = 0; i < THREADS; i++) if (pthread_create(&t[i], NULL, storm, (void *)i)) abort();
        for (int i = 0; i < THREADS; i++) pthread_join(t[i], NULL);
    }
    check(!atomic_load(&bad), "48 threads starting at once, 40 times, half of them before there's a key");
    check(atomic_load(&spguest_tlv_slot) == (direct ? tls.key : 0), direct ? "read directly" : "never read directly");
    check(!on_thread(two_images, NULL), "this program's own thread-locals, dyld's, beside the guest's");
    unmade(direct);
    if (pthread_key_create(&early_key, early)) abort();
    on_thread(first_two, NULL);  // makes the storage's key, between the two
    if (pthread_key_create(&late_key, late)) abort();
    on_thread(leaves, NULL);
    check(early_key < tls.key && atomic_load(&early_value) == 60, "a destructor before the storage's finds the thread's values");
    check(late_key > tls.key && atomic_load(&late_value) == 5, "one after it starts from the template");
    pthread_key_delete(early_key);
    pthread_key_delete(late_key);
#if !__has_feature(thread_sanitizer)  // whose own locks a signal handler's atomics can take twice
    check(signals(true, 5000), "5000 signals during accesses, whose handler makes its own");
    wrong = 0;
    for (int i = 0; i < 50; i++) wrong += !signals(false, 1);
    check(!wrong, "a signal handler makes a thread's first access, 50 times");
#else
    (void)signals;
#endif
}

// OSes that keep the values somewhere else.
static pthread_t checker;
static uintptr_t one_along(uint64_t key) { return spguest_tlv_slot_address(key + 1); }
static uintptr_t nowhere(uint64_t key) { return key * 8; }  // the register holds nothing: page zero
static uintptr_t only_here(uint64_t key) { return pthread_equal(pthread_self(), checker) ? spguest_tlv_slot_address(key) : 0; }
static uintptr_t here_of_all(uint64_t key) {  // every thread's reads find the first thread's values
    static uintptr_t first;
    if (pthread_equal(pthread_self(), checker)) first = spguest_tlv_slot_address(key);
    return first;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);  // what a crash was in the middle of
    signal(SIGUSR1, handler);
    checker = pthread_self();
    uint8_t *block = calloc(1, BLOCK);
    *(int *)block = 5;
    *(int *)(block + FAR) = 9;
    tls.tmpl = block;
    tls.size = BLOCK;
    tls.align = 64;
    near_tlv[0] = far_tlv[0] = (uint64_t)spguest_tlv_bootstrap;
    far_tlv[2] = FAR;

    // The tests' own eyes.
    int seen = 0;
    static const int xs[] = {1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,19,20,21,22,23,24,25,26,27,28};
    void *p;
    for (int i = 0; i < 25; i++) seen += sp_tlv_changed((Accessor)&changes_x[5 * i], near_tlv, &p) == 1ull << xs[i];
    for (int i = 0; i < 32; i++) seen += sp_tlv_changed((Accessor)&changes_q[5 * i], near_tlv, &p) == 1ull << (32 + i);
    check(seen == 57, "a change to any one register the ABI preserves would be seen");
    unmade(false);

    // The load's check.
    pthread_key_t next, after;
    pthread_key_create(&next, NULL);
    pthread_key_delete(next);
    slot_address = spguest_tlv_slot_address;
    check(tls_direct_works(), "a direct read agrees with pthread_getspecific on this OS");
    slot_address = one_along;
    check(!tls_direct_works(), "an array moved by an entry is noticed");
    slot_address = nowhere;
    check(!tls_direct_works(), "one that isn't there is noticed, with no crash");
    slot_address = only_here;
    check(!tls_direct_works(), "one that's only right on the first thread is noticed");
    slot_address = here_of_all;
    check(!tls_direct_works(), "one that isn't the thread's own is noticed");
    slot_address = spguest_tlv_slot_address;
    pthread_key_create(&after, NULL);
    check(after == next && !tls.key && !atomic_load(&spguest_tlv_slot), "the check leaves no key behind, and publishes nothing");
    pthread_key_delete(after);
    static pthread_key_t all[TLS_SLOTS];
    int n = 0;
    while (n < TLS_SLOTS && !pthread_key_create(&all[n], NULL)) n++;
    check(n > 1 && all[n - 1] == TLS_SLOTS - 1, "the last key libpthread gives is the array's last");
    check(!tls_direct_works(), "no key left for the check is a no");
    pthread_key_delete(all[--n]);
    check(tls_direct_works() && !tls_slot_exists(0) && !tls_slot_exists(TLS_SLOTS), "the array's last key reads directly, and none past it would");
    while (n) pthread_key_delete(all[--n]);

    unmade(true);
    run("read directly:", true);
    unmade(false);
    run("what's left when the check says no:", false);

    printf("tlv: %d failure(s)\n", failures);
    return failures ? 1 : 0;
}
