// guesttest's thread-locals: the accessor in ../spguest_tlv.S and its half in ../spguest.c, by themselves, so
// the cases a guest can't reach are too: before the key is published, a direct read that disagrees, a key past
// the thread's array, and no key left. spguest.c is included, not linked, to get at its statics.
// The toy covers the same accessor from a real guest. From build.sh mac, plain and under ASan and TSan.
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

// What the link's check asks for the slot's address: the real one, or an OS that moved it.
static uintptr_t (*slot_address)(uint64_t key);
static uintptr_t test_slot_address(uint64_t key) { return slot_address(key); }

#define posix_memalign trashing_memalign
#define spguest_tlv_slot_address test_slot_address
#include "../spguest.c"
#undef spguest_tlv_slot_address
#undef posix_memalign
extern uintptr_t spguest_tlv_slot_address(uint64_t key);

#include "tlvregs.h"

static int failures;
static void check(bool ok, const char *what) {
    printf("%s %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

// Two variables of a pretend image: an int that starts at 5, and one far into the block that starts at 9.
#define BLOCK 4096
#define FAR 4000
static uint64_t near_tlv[3], far_tlv[3];
static int *near_(void) { const char *w; return sp_tlv_checked(near_tlv, 0, &w); }
static int *far_(void) { const char *w; return sp_tlv_checked(far_tlv, 0, &w); }

static void *on_thread(void *(*f)(void *), void *arg) {
    pthread_t t;
    void *r = NULL;
    if (pthread_create(&t, NULL, f, arg)) abort();
    pthread_join(t, &r);
    return r;
}

// Registers: the thread's first access allocates, the second doesn't. Returns the register that changed.
static void *registers(void *fast) {
    const char *slow_which, *fast_which;
    void *a = sp_tlv_checked(near_tlv, 0, &slow_which);
    void *b = sp_tlv_checked(near_tlv, fast != NULL, &fast_which);
    if (slow_which) { printf("     first access changed %s\n", slow_which); return "x"; }
    if (fast_which) { printf("     later access changed %s\n", fast_which); return "x"; }
    return a && a == b ? NULL : "x";
}

// Many threads: each has the template's values, its own storage, and keeps both, whatever the slot does.
#define THREADS 48
static atomic_int gate, bad;
static atomic_bool stop;
static void *storm(void *arg) {
    int me = (int)(intptr_t)arg;
    atomic_fetch_add(&gate, 1);
    while (atomic_load(&gate) < THREADS) sched_yield();
    int *n = near_(), *f = far_();
    if (!n || !f || *n != 5 || *f != 9) { atomic_fetch_add(&bad, 1); return NULL; }
    *n = me;
    *f = -me;
    for (int i = 0; i < 2000 || (me < 4 && !atomic_load(&stop)); i++)
        if (near_() != n || far_() != f || *n != me || *f != -me) { atomic_fetch_add(&bad, 1); break; }
    return NULL;
}
static bool storms(int rounds, bool flip) {
    uint64_t key = atomic_load(&spguest_tlv_slot);
    atomic_store(&bad, 0);
    for (int r = 0; r < rounds; r++) {
        pthread_t t[THREADS];
        atomic_store(&gate, 0);
        atomic_store(&stop, false);
        if (flip) atomic_store(&spguest_tlv_slot, 0);  // these threads start before the key is published
        for (intptr_t i = 0; i < THREADS; i++) if (pthread_create(&t[i], NULL, storm, (void *)i)) abort();
        if (flip) {
            while (atomic_load(&gate) < THREADS) sched_yield();
            for (int i = 0; i < 200; i++) atomic_store(&spguest_tlv_slot, i & 1 ? 0 : key);
        }
        atomic_store(&spguest_tlv_slot, key);
        atomic_store(&stop, true);
        for (int i = 0; i < THREADS; i++) pthread_join(t[i], NULL);
    }
    return !atomic_load(&bad);
}

// Teardown: a key made after ours, whose destructor uses a thread-local once ours has freed the storage. It
// gets the template again, as under dyld, and that is freed in the next round of destructors.
static pthread_key_t late_key;
static atomic_int late_value;
static void late(void *unused) {
    (void)unused;
    int *n = near_();
    atomic_store(&late_value, n ? *n : -1);
    if (n) *n = 77;
    if (near_() != n || *far_() != 9) atomic_store(&late_value, -2);
}
static void *leaves(void *unused) {
    (void)unused;
    *near_() = 60;
    pthread_setspecific(late_key, "x");
    return NULL;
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

static uintptr_t elsewhere(uint64_t key) {  // the array moved by one entry
    return spguest_tlv_slot_address(key + 1);
}
static uintptr_t nowhere(uint64_t key) { return key * 8; }  // the register holds nothing: page zero

int main(void) {
    slot_address = spguest_tlv_slot_address;
    uint8_t *block = calloc(1, BLOCK);
    *(int *)block = 5;
    *(int *)(block + FAR) = 9;
    tls.tmpl = block;
    tls.size = BLOCK;
    tls.align = 64;
    near_tlv[0] = far_tlv[0] = (uint64_t)spguest_tlv_bootstrap;
    far_tlv[2] = FAR;

    // Before the link publishes the key.
    check(!atomic_load(&spguest_tlv_slot), "nothing is published to start with");
    int *early = near_();
    check(early && *early == 5 && !((uintptr_t)early & 63), "an access before the key is published works");
    check(!on_thread(registers, NULL), "registers are preserved with nothing published");
    *early = 6;

    // The link's check, on this OS, with this thread's storage already there.
    check(tls.key >= 256 && tls.key < TLS_SLOTS, "the key is one of the array's");
    check(tls_slot_agrees(tls.key), "a direct read agrees with pthread_getspecific on this OS");
    check(near_() == early && *early == 6, "the check leaves the thread's storage alone");
    atomic_store(&spguest_tlv_slot, tls.key);
    check(near_() == early && *early == 6, "the same storage, read directly");

    check(!on_thread(registers, "fast"), "registers are preserved: x1-x15, x19-x29, sp, q0-q31, and the flags when direct");
    check(storms(20, false), "48 threads starting at once, 20 times");
    check(storms(20, true), "48 threads across the key being published and withdrawn, 20 times");
    check(!on_thread(two_images, NULL), "this program's own thread-locals, dyld's, beside the guest's");
    if (pthread_key_create(&late_key, late)) abort();
    on_thread(leaves, NULL);
    check(late_key > tls.key && atomic_load(&late_value) == 5, "an access from a destructor after ours starts from the template");

    // An OS that keeps the values elsewhere: the check says so, and doesn't crash finding out.
    slot_address = elsewhere;
    check(!tls_slot_agrees(tls.key), "a moved array fails the check");
    slot_address = nowhere;
    check(!tls_slot_agrees(tls.key), "an unmapped one fails it too");
    slot_address = spguest_tlv_slot_address;
    check(!tls_slot_agrees(0) && !tls_slot_agrees(TLS_SLOTS) && !tls_slot_agrees(1u << 30), "key 0 and keys past the array fail it");
    check(near_() == early && *early == 6, "and the thread's storage is still there");
    atomic_store(&spguest_tlv_slot, 0);
    check(!on_thread(registers, NULL) && near_() == early, "accesses then go the slow way, to the same storage");

    // Every other key taken: the last one works, and none left is an error rather than key 0.
    static pthread_key_t all[TLS_SLOTS];
    int n = 0;
    while (n < TLS_SLOTS && !pthread_key_create(&all[n], NULL)) n++;
    check(n > 1 && all[n - 1] == TLS_SLOTS - 1, "the last key libpthread gives is the array's last");
    pthread_key_t ours = tls.key;
    tls.once = (pthread_once_t)PTHREAD_ONCE_INIT;
    pthread_once(&tls.once, tls_init_key);
    check(tls.key_error == EAGAIN, "no key left is an error");
    pthread_key_delete(all[n - 1]);
    tls.once = (pthread_once_t)PTHREAD_ONCE_INIT;
    pthread_once(&tls.once, tls_init_key);
    bool agrees = tls_slot_agrees(tls.key);
    atomic_store(&spguest_tlv_slot, tls.key);
    check(!tls.key_error && tls.key == TLS_SLOTS - 1 && agrees && !on_thread(registers, "fast"), "the last key reads directly");
    tls.key = ours;

    printf("tlv: %d failure(s)\n", failures);
    return failures ? 1 : 0;
}
