// spalias.h by itself on the Mac: writes racing with the release, and a kernel that refuses. Built and run by
// MemoryPartsTests:
//   clang -arch arm64 -O1 shims/system/test/alias.c -o alias && ./alias    # exits 1 with a line on a failure
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

static int refuse_none, refuse_rw, refuse_remap;  // how many of each fail from now on
static kern_return_t test_protect(vm_map_t t, vm_address_t a, vm_size_t n, boolean_t max, vm_prot_t p) {
    int *refuse = p ? &refuse_rw : &refuse_none;
    return *refuse > 0 && (*refuse)-- ? KERN_FAILURE : vm_protect(t, a, n, max, p);
}
static kern_return_t test_remap(vm_map_t t, vm_address_t *a, vm_size_t n, vm_address_t mask, int flags, vm_map_t from, vm_address_t src,
                                boolean_t copy, vm_prot_t *cur, vm_prot_t *max, vm_inherit_t inherit) {
    return refuse_remap > 0 && refuse_remap-- ? KERN_FAILURE : vm_remap(t, a, n, mask, flags, from, src, copy, cur, max, inherit);
}
#define vm_protect test_protect
#define vm_remap test_remap
#include "../spalias.h"
#undef vm_protect
#undef vm_remap

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)
#define PAGE 0x4000
#define PAGES 512

static _Atomic bool stop;
static _Atomic unsigned long writes;
static void *writer(void *arg) {
    size_t from = (size_t)arg;
    for (uint64_t v = 1; !stop; v++)
        for (size_t i = from; i < PAGES; i += 3) {
            uint64_t *at = (uint64_t *)(text + i * PAGE);
            if (!spa_write(at, &v, sizeof v) || *(volatile uint64_t *)at != v) CHECK(false, "a write was lost on page %zu", i);
            writes++;
        }
    return NULL;
}
static bool writes_land(uint64_t v) {
    return spa_write((void *)(text + 7 * PAGE), &v, sizeof v) && *(volatile uint64_t *)(text + 7 * PAGE) == v;
}

int main(void) {
    alarm(50);
    uint64_t v = 1;
    CHECK(!spa_release() && !spa_write(&v, &v, sizeof v), "no client: nothing released or written");
    text_len = PAGES * PAGE;
    text = (uintptr_t)mmap(NULL, text_len, PROT_READ | PROT_EXEC, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(!spa_release() && !spa_write((void *)text, &v, sizeof v), "no alias: nothing released or written");
    vm_address_t w = 0;
    vm_prot_t cur, max;
    CHECK(!vm_remap(mach_task_self(), &w, text_len, 0, VM_FLAGS_ANYWHERE, mach_task_self(), text, FALSE, &cur, &max, VM_INHERIT_NONE) &&
          !vm_protect(mach_task_self(), w, text_len, FALSE, VM_PROT_READ | VM_PROT_WRITE), "the alias");
    text_w = w;
    uint8_t outside = 0;
    CHECK(!spa_write(&outside, &v, 1) && !spa_write((void *)(text + text_len - 4), &v, 8), "a write that isn't inside isn't taken");

    pthread_t t[3];
    for (size_t i = 0; i < 3; i++) pthread_create(&t[i], NULL, writer, (void *)i);
    int n = 0;
    for (; n < 1000; n++, usleep(50)) if (!spa_release()) break;  // the pause lets the writers have the lock
    stop = true;
    for (int i = 0; i < 3; i++) pthread_join(t[i], NULL);
    CHECK(n == 1000 && writes > 10000, "%d releases among %lu writes, each read back", n, writes);

    refuse_none = 1;
    CHECK(!spa_release() && text_w == w && writes_land(100), "dropping refused: the alias still writes");
    refuse_rw = 1;
    CHECK(spa_release() && text_w == w && writes_land(101), "read-write refused once: made again, same address, still writes");
    uint64_t kept = *(volatile uint64_t *)(text + 8 * PAGE);
    refuse_rw = 1;
    CHECK(spa_release() && *(volatile uint64_t *)(text + 8 * PAGE) == kept, "and the code is as it was");
    CHECK(spa_release() && writes_land(102), "the next release is an ordinary one");
    refuse_rw = refuse_remap = 1;
    CHECK(!spa_release() && !text_w && !spa_write((void *)text, &v, sizeof v), "all refused: no alias, said so, no fault");
    return 0;
}
