// The stats' memory lines, called after each of their windows (spm_window): "memory parts:" (spmemory.h) always, and with
// SP_MEMORY_TAGS=<seconds> (1: 240), off by default, "memory tags:": once, that long after the game's first frame and in play, what
// kinds of memory the app has mapped, by the kernel's VM tags. For the part of the footprint that isn't Metal's, which the kernel's
// accounts (spmemory.h) don't take apart: malloc's kinds, memory the client maps itself (untagged), stacks. Tags and totals
// only: no address or path. SP_MEMORY_TAGS=<seconds>,malloc adds how much of malloc's memory is in use, which stops every thread that
// allocates while it counts. How to read it: docs/internals/shims.md.
#ifndef SP_MEMTAGS_H
#define SP_MEMTAGS_H
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <pthread/qos.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "spmemory.h"

// In libSystem on every platform; the iOS SDK has no header for it.
extern kern_return_t mach_vm_page_range_query(vm_map_t, uint64_t address, uint64_t size, uint64_t dispositions, uint64_t *count);

// One call about a whole region can take as long as 8 ms, and nothing says what the kernel holds meanwhile. So the regions
// are listed without their pages, and those asked for SPT_PAGES at a time (about 0.02 ms), with a rest now and then. It
// took 1.1 s for a 3 GB heap, and held other threads up hardly more than doing nothing did (docs/internals/shims.md).
enum { SPT_PAGES = 256, SPT_CALLS = 16, SPT_REST_US = 500, SPT_MOST_S = 5 };

typedef struct { uint64_t mapped, resident, dirty, compressed, file; unsigned regions; } spt_sum;  // pages, but `mapped`: bytes
typedef struct {
    spt_sum tag[256];
    uint64_t longest_ns, calls_ns, all_ns;
    unsigned calls;
    bool cut;   // it ran out of time
    bool left;  // the app left play meanwhile
} spt_look;

static inline void spt_count(spt_sum *s, const int *disposition, uint64_t n) {
    for (uint64_t i = 0; i < n; i++) {
        int d = disposition[i];
        if (d & VM_PAGE_QUERY_PAGE_PAGED_OUT) s->compressed++;
        if (!(d & VM_PAGE_QUERY_PAGE_PRESENT)) continue;
        s->resident++;
        if (d & VM_PAGE_QUERY_PAGE_EXTERNAL) s->file++;
        else if ((d & VM_PAGE_QUERY_PAGE_DIRTY) && !(d & VM_PAGE_QUERY_PAGE_REUSABLE)) s->dirty++;  // reusable: freed, not in the footprint
    }
}

// Stops soon after in_play, asked at every rest, says no.
static inline void spt_take(spt_look *l, double most_s, bool (*in_play)(void)) {
    int disposition[SPT_PAGES];
    memset(l, 0, sizeof *l);
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), page = vm_kernel_page_size;
    vm_address_t a = 0;
    natural_t depth = 0;
#define SPT_TIMED(call) do { \
        uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); \
        call; \
        t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t; \
        l->calls_ns += t; \
        if (t > l->longest_ns) l->longest_ns = t; \
        if (++l->calls % SPT_CALLS == 0) { \
            usleep(SPT_REST_US); \
            if (!in_play()) { l->left = true; goto done; } \
        } \
    } while (0)
    for (;;) {
        vm_size_t size = 0;
        vm_region_submap_short_info_data_64_t r;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_SHORT_INFO_COUNT_64;
        kern_return_t kr;
        SPT_TIMED(kr = vm_region_recurse_64(mach_task_self(), &a, &size, &depth, (vm_region_recurse_info_t)&r, &count));
        if (kr) break;
        if (r.is_submap) { depth++; continue; }
        spt_sum *s = &l->tag[r.user_tag & 255];
        s->regions++;
        s->mapped += size;
        for (uint64_t at = a, end = a + size; r.protection && at < end; at += SPT_PAGES * page) {
            uint64_t n = (end - at + page - 1) / page;
            if (n > SPT_PAGES) n = SPT_PAGES;
            SPT_TIMED(kr = mach_vm_page_range_query(mach_task_self(), at, n * page, (uint64_t)(uintptr_t)disposition, &n));
            if (!kr) spt_count(s, disposition, n);  // refused: unmapped since
            if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start > most_s * 1e9) { l->cut = true; goto done; }
        }
        a += size;
    }
done:
    l->all_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
#undef SPT_TIMED
}

static inline const char *spt_name(int tag, char other[16]) {
    switch (tag) {
    case 0: return "untagged";  // the client's own mmap and vm_allocate, and its image
    case VM_MEMORY_MALLOC: return "malloc";
    case VM_MEMORY_MALLOC_SMALL: return "malloc small";
    case VM_MEMORY_MALLOC_LARGE: return "malloc large";
    case VM_MEMORY_MALLOC_HUGE: return "malloc huge";
    case VM_MEMORY_REALLOC: return "realloc";
    case VM_MEMORY_MALLOC_TINY: return "malloc tiny";
    case VM_MEMORY_MALLOC_LARGE_REUSABLE: return "malloc large, reusable";
    case VM_MEMORY_MALLOC_LARGE_REUSED: return "malloc large, reused";
    case VM_MEMORY_MALLOC_NANO: return "malloc nano";
    case VM_MEMORY_MALLOC_MEDIUM: return "malloc medium";
    case VM_MEMORY_IOKIT: return "IOKit";
    case VM_MEMORY_STACK: return "stacks";
    case VM_MEMORY_GUARD: return "guards";
    case VM_MEMORY_SHARED_PMAP: return "shared";
    case VM_MEMORY_DYLIB: return "dylibs";
    case VM_MEMORY_COREGRAPHICS: return "CoreGraphics";
    case VM_MEMORY_DYLD: return "dyld";
    case VM_MEMORY_SQLITE: return "SQLite";
    case VM_MEMORY_IOSURFACE: return "IOSurface";
    case VM_MEMORY_AUDIO: return "audio";
    case VM_MEMORY_OS_ALLOC_ONCE: return "alloc once";
    case VM_MEMORY_IOACCELERATOR: return "IOAccelerator";
    }
    snprintf(other, 16, "tag %d", tag);
    return other;
}

static inline unsigned long long spt_mb(uint64_t pages) { return pages * vm_kernel_page_size >> 20; }

static inline void spt_say(const spt_look *l, uint64_t play_s, void (*say)(const char *)) {
    char line[256], other[16];
    spt_sum all = {0};
    bool said[256] = {0};
    for (int i = 0; i < 256; i++) {
        const spt_sum *s = &l->tag[i];
        all.dirty += s->dirty, all.compressed += s->compressed, all.file += s->file, all.regions += s->regions;
    }
    snprintf(line, sizeof line, "memory tags: %llu s after the first frame, all: dirty %llu, compressed %llu, file %llu MB, %u regions | took %.2f s, "
             "%.0f ms of it in %u calls, the longest %.2f ms%s", (unsigned long long)play_s, spt_mb(all.dirty), spt_mb(all.compressed), spt_mb(all.file),
             all.regions, l->all_ns / 1e9, l->calls_ns / 1e6, l->calls, l->longest_ns / 1e6, l->cut ? " | CUT SHORT: the rest isn't in it" : "");
    say(line);
    for (int k = 0; k < 256; k++) {  // the largest first, down to 1 MB
        int most = -1;
        for (int i = 0; i < 256; i++) {
            const spt_sum *s = &l->tag[i];
            if (said[i] || spt_mb(s->dirty + s->compressed) < 1) continue;
            if (most < 0 || s->dirty + s->compressed > l->tag[most].dirty + l->tag[most].compressed) most = i;
        }
        if (most < 0) break;
        said[most] = true;
        const spt_sum *s = &l->tag[most];
        snprintf(line, sizeof line, "memory tags: %s: dirty %llu, compressed %llu, resident %llu, mapped %llu MB, %u regions", spt_name(most, other),
                 spt_mb(s->dirty), spt_mb(s->compressed), spt_mb(s->resident), (unsigned long long)s->mapped >> 20, s->regions);
        say(line);
    }
}

// On the stats' thread, after each window. `frames`: how many the client has presented so far. `line_too`: the window was long
// enough for its line. `in_play`: whether the app has been in play since that window ended, or NULL when it wasn't all
// through it: the look waits for a window that was, and starts over at a later one if the app leaves meanwhile. So it
// neither measures an interruption nor runs into the next window, which a change of mode ends at once.
static inline void spm_window(uint64_t frames, bool line_too, bool (*in_play)(void), void (*say)(const char *)) {
    static int after = -1;
    static bool with_malloc;
    static uint64_t first;  // when the first frame was seen, at the end of a window of any length
    char line[320];
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!first && frames) first = now;
    if (!line_too) return;
    task_vm_info_data_t vm;
    if (spm_read(&vm)) {
        spm_text(&vm, "", line, sizeof line);
        say(line);
    }
    if (after < 0) {
        const char *e = getenv("SP_MEMORY_TAGS");
        after = e && atoi(e) > 0 ? (atoi(e) == 1 ? 240 : atoi(e)) : 0;
        with_malloc = e && strstr(e, ",malloc");
    }
    if (!after || !first || !in_play || (now - first) / 1000000000 < (uint64_t)after) return;
    spt_look *l = malloc(sizeof *l);
    if (!l) return;
    // The stats' thread is a background one: there the same look took 32 s, and it could be set aside holding a lock the
    // game waits for. So it's raised for this, and put back.
    qos_class_t was = qos_class_self();
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    spt_take(l, SPT_MOST_S, in_play);
    bool whole = !l->left && in_play();
    if (whole) {
        after = 0;
        spt_say(l, (now - first) / 1000000000, say);
    }
    free(l);
    malloc_statistics_t m = {0};
    now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (whole && with_malloc) malloc_zone_statistics(NULL, &m);
    uint64_t took = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - now;
    if (was != QOS_CLASS_UNSPECIFIED) pthread_set_qos_class_self_np(was, 0);
    if (!whole || !with_malloc) return;
    snprintf(line, sizeof line, "memory tags: malloc has %llu MB in use of %llu MB it holds (%u blocks; counted in %.1f ms)", (unsigned long long)m.size_in_use >> 20,
             (unsigned long long)m.size_allocated >> 20, m.blocks_in_use, took / 1e6);
    say(line);
}
#endif
