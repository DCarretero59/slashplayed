// Background Metal GPU gate and in-flight command-buffer drainer. #included in the generated
// libspAppKit.m (gen_stubs.py EXTRA_INCLUDES) after spthermal.m and before spstats.m and sphover.m.
//
// iOS and visionOS reject any Metal GPU submission while an app is backgrounded with
// kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted (NSError code 7), even when a
// UIBackgroundTask keeps the process unsuspended to hold the game's server connection. Left
// ungated, the client's render workers keep committing command buffers in the background,
// triggering hundreds of DeviceLost resets while GPU work is blocked and leaving textures, UI
// atlases, and drawables flickering or missing on foreground resume.
//
// Three-state lock-free gate (ACTIVE -> DRAINING -> PAUSED -> ACTIVE) packed into a single 64-bit
// atomic word (`spgpu_gate.h`), hooked on the concrete MTLCommandBuffer class's enqueue/commit and
// CAMetalLayer's nextDrawable:
// - ACTIVE: zero-mutex foreground fast path. Commit and enqueue update the packed gate word via
//   CAS/fetch_sub and record committed buffers into a lock-free 256-slot retained atomic ring
//   (moving any still-live evicted buffer to an overflow list so no live CB can slip past drain).
// - DRAINING (start of sceneDidEnterBackground:): blocks new enqueue/nextDrawable/un-enqueued
//   commits while allowing any already-enqueued command buffer to commit so its command queue does
//   not stall behind it, then transitions to PAUSED and waits for in-flight commit calls to exit.
// - PAUSED (before sceneDidEnterBackground: returns): drains every still-running command buffer
//   from the 256-slot ring and overflow list with a bounded waitUntilCompleted timeout, parks
//   worker-thread GPU calls on a condition variable, and keeps spuikit.m's main thread parked in
//   UIKit's run loop.
// - ACTIVE (sceneWillEnterForeground: / sceneDidBecomeActive:): clears the state bits (and any
//   leaked enqueued_open count from uncommitted buffers), wakes all parked worker threads, and
//   wakes UIKit's run loop to hand control back to the client seamlessly.

#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>

#include "spgpu_gate.h"

typedef void (*sp_gpu_void_fn)(id, SEL);
typedef id (*sp_gpu_drawable_fn)(id, SEL);

static void sp_stats_record_commit(id<MTLCommandBuffer> cb);  // spframe.m
static void sp_stats_drawable(uint64_t ns);  // spframe.m
static void spml_waits(BOOL begins);  // spmainlow.m
static void sp_aside_attach(id<MTLDevice> dev);  // spaside.m, and the next
static BOOL sp_aside_bring_back(void);
#if !defined(SP_GPU_TEST_HARNESS) && !defined(SP_ASIDE_TEST_HARNESS)
static void sp_hang_enter_background(void);  // sphang.m
static void sp_hang_enter_foreground(void);  // sphang.m
#endif

static pthread_mutex_t sp_gpu_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sp_gpu_cond = PTHREAD_COND_INITIALIZER;
static _Atomic uint64_t sp_gpu_gate = SP_GPU_ACTIVE;
static _Atomic int sp_gpu_hooked = 0;
// Main thread: the last pause left nothing running on the GPU, so its memory is still (spaside.m).
static BOOL sp_gpu_drained;
static _Atomic uint64_t sp_gpu_parked_count = 0;
static _Atomic uint64_t sp_gpu_dropped_main_count = 0;

// Lock-free retained ring of recent command buffers (+1 CFBridgingRetain ownership per slot).
static _Atomic(void *) sp_gpu_ring[SP_GPU_RING_SIZE];
static _Atomic uint32_t sp_gpu_ring_head = 0;
// Protected by sp_gpu_lock; only touched if an evicted 256-old slot is still live on the GPU.
static NSMutableArray<id<MTLCommandBuffer>> *sp_gpu_overflow;

static _Atomic(void *) sp_gpu_enqueue_orig_imp;
static _Atomic(void *) sp_gpu_commit_orig_imp;
static _Atomic(void *) sp_gpu_next_drawable_orig_imp;

static uint64_t sp_gpu_drain_enqueue_ms = 50;
static uint64_t sp_gpu_drain_commit_ms = 200;
static uint64_t sp_gpu_wait_completed_ms = 1500;

static void sp_gpu_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] gpu: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] gpu: %s\n", s.UTF8String);
}

static uint64_t sp_gpu_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

#ifndef SP_GPU_TEST_HARNESS
static BOOL sp_gpu_is_main_thread(void) {
    return pthread_main_np() != 0;
}
#endif

// Lock-free check used by spuikit.m (sp_before_waiting, sp_stall_watch) and sphover.m.
// Returns NO before Metal hooks are attached so the start screen is never held in UIKit.
static BOOL sp_gpu_is_paused(void) {
    return atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire) != 0 &&
           sp_gpu_word_state(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) != SP_GPU_ACTIVE;
}

static void sp_gpu_kick_waiters(void) {
    pthread_mutex_lock(&sp_gpu_lock);
    pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);
}

static void sp_gpu_wait_cond_ms_locked(uint64_t timeout_ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t nsec = (uint64_t)ts.tv_nsec + (timeout_ms % 1000) * 1000000ULL;
    ts.tv_sec += (time_t)(timeout_ms / 1000 + nsec / 1000000000ULL);
    ts.tv_nsec = (long)(nsec % 1000000000ULL);
    pthread_cond_timedwait(&sp_gpu_cond, &sp_gpu_lock, &ts);
}

static void sp_gpu_park_worker(void) {
    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_word_state(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) != SP_GPU_ACTIVE) {
        atomic_fetch_add_explicit(&sp_gpu_parked_count, 1, memory_order_relaxed);
        while (sp_gpu_word_state(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) != SP_GPU_ACTIVE)
            pthread_cond_wait(&sp_gpu_cond, &sp_gpu_lock);
    }
    pthread_mutex_unlock(&sp_gpu_lock);
}

static void sp_gpu_retire_evicted(void *old_ptr) {
    id<MTLCommandBuffer> old = (__bridge_transfer id<MTLCommandBuffer>)old_ptr;
    MTLCommandBufferStatus st = old.status;
    if (st != MTLCommandBufferStatusCompleted && st != MTLCommandBufferStatusError) {
        pthread_mutex_lock(&sp_gpu_lock);
        if (!sp_gpu_overflow) sp_gpu_overflow = [NSMutableArray new];
        // Prune already-completed entries if the overflow list ever grows past 64.
        if (sp_gpu_overflow.count >= 64) {
            NSMutableArray<id<MTLCommandBuffer>> *live = [NSMutableArray arrayWithCapacity:sp_gpu_overflow.count];
            for (id<MTLCommandBuffer> item in sp_gpu_overflow) {
                MTLCommandBufferStatus ist = item.status;
                if (ist != MTLCommandBufferStatusCompleted && ist != MTLCommandBufferStatusError)
                    [live addObject:item];
            }
            sp_gpu_overflow = live;
        }
        [sp_gpu_overflow addObject:old];
        pthread_mutex_unlock(&sp_gpu_lock);
    }
}

// Releases already-completed/errored command buffers retained in the ring and overflow list without
// pausing GPU submissions. Called on sceneWillResignActive: and memory warnings so completed Metal
// command-buffer storage can be reclaimed before iOS enforces the tighter background Jetsam limit.
static NSUInteger sp_gpu_release_completed(void) {
    if (!atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return 0;
    NSUInteger freed = 0;
    for (uint32_t i = 0; i < SP_GPU_RING_SIZE; i++) {
        void *p = atomic_exchange_explicit(&sp_gpu_ring[i], NULL, memory_order_acq_rel);
        if (!p) continue;
        id<MTLCommandBuffer> cb = (__bridge_transfer id<MTLCommandBuffer>)p;
        MTLCommandBufferStatus st = cb.status;
        if (st == MTLCommandBufferStatusCompleted || st == MTLCommandBufferStatusError) {
            freed++;
            continue;
        }
        // Still live on the GPU: try to place back into the empty slot, else keep in overflow.
        void *expected = NULL;
        void *retained = (__bridge_retained void *)cb;
        if (!atomic_compare_exchange_strong_explicit(&sp_gpu_ring[i], &expected, retained,
                                                     memory_order_acq_rel, memory_order_relaxed)) {
            sp_gpu_retire_evicted(retained);
        }
    }
    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_overflow.count > 0) {
        NSMutableArray<id<MTLCommandBuffer>> *live = [NSMutableArray arrayWithCapacity:sp_gpu_overflow.count];
        for (id<MTLCommandBuffer> item in sp_gpu_overflow) {
            MTLCommandBufferStatus ist = item.status;
            if (ist == MTLCommandBufferStatusCompleted || ist == MTLCommandBufferStatusError) freed++;
            else [live addObject:item];
        }
        sp_gpu_overflow = live.count ? live : nil;
    }
    pthread_mutex_unlock(&sp_gpu_lock);
    return freed;
}

static dispatch_queue_t sp_gpu_drain_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        q = dispatch_queue_create("com.strawdynamics.slashplayed.gpu.drain", attr);
    });
    return q;
}

static void sp_gpu_enqueue(id<MTLCommandBuffer> cb, SEL _cmd) {
    BOOL was_not_enqueued = ([cb status] == MTLCommandBufferStatusNotEnqueued);
    uint64_t w = atomic_load_explicit(&sp_gpu_gate, memory_order_relaxed);
    for (;;) {
        if (sp_gpu_word_state(w) != SP_GPU_ACTIVE) {
            if (sp_gpu_is_main_thread()) {
                atomic_fetch_add_explicit(&sp_gpu_dropped_main_count, 1, memory_order_relaxed);
                return;
            }
            sp_gpu_park_worker();
            w = atomic_load_explicit(&sp_gpu_gate, memory_order_relaxed);
            continue;
        }
        uint64_t add_open = (was_not_enqueued && sp_gpu_word_open_enqueued(w) < SP_GPU_OPEN_MASK)
                            ? SP_GPU_ONE_OPEN : 0ULL;
        uint64_t next = w + SP_GPU_ONE_ENQ + add_open;
        if (atomic_compare_exchange_weak_explicit(&sp_gpu_gate, &w, next,
                                                  memory_order_acquire, memory_order_relaxed))
            break;
    }

    sp_gpu_void_fn orig = (sp_gpu_void_fn)atomic_load_explicit(&sp_gpu_enqueue_orig_imp, memory_order_acquire);
    if (orig) orig(cb, _cmd);

    uint64_t prev = atomic_fetch_sub_explicit(&sp_gpu_gate, SP_GPU_ONE_ENQ, memory_order_release);
    if (sp_gpu_word_state(prev) != SP_GPU_ACTIVE && sp_gpu_word_in_enqueue(prev) == 1)
        sp_gpu_kick_waiters();
}

static void sp_gpu_commit(id<MTLCommandBuffer> cb, SEL _cmd) {
    uint64_t w = atomic_load_explicit(&sp_gpu_gate, memory_order_relaxed);
    BOOL asked_status = NO;
    BOOL was_enqueued = NO;
    int entry_state = SP_GPU_ACTIVE;

    for (;;) {
        if (!asked_status && (sp_gpu_word_state(w) != SP_GPU_ACTIVE || sp_gpu_word_open_enqueued(w) > 0)) {
            was_enqueued = ([cb status] == MTLCommandBufferStatusEnqueued);
            asked_status = YES;
        }
        entry_state = sp_gpu_word_state(w);
        if (entry_state == SP_GPU_PAUSED || (entry_state == SP_GPU_DRAINING && !was_enqueued)) {
            if (sp_gpu_is_main_thread()) {
                atomic_fetch_add_explicit(&sp_gpu_dropped_main_count, 1, memory_order_relaxed);
                return;
            }
            sp_gpu_park_worker();
            w = atomic_load_explicit(&sp_gpu_gate, memory_order_relaxed);
            continue;
        }
        BOOL dec_open = was_enqueued && sp_gpu_word_open_enqueued(w) > 0;
        uint64_t next = w + SP_GPU_ONE_COMMIT - (dec_open ? SP_GPU_ONE_OPEN : 0ULL);
        if (atomic_compare_exchange_weak_explicit(&sp_gpu_gate, &w, next,
                                                  memory_order_acquire, memory_order_relaxed)) {
            if (dec_open && entry_state == SP_GPU_DRAINING && sp_gpu_word_open_enqueued(w) == 1)
                sp_gpu_kick_waiters();
            break;
        }
    }

    if (entry_state == SP_GPU_ACTIVE) sp_stats_record_commit(cb);
    sp_gpu_void_fn orig = (sp_gpu_void_fn)atomic_load_explicit(&sp_gpu_commit_orig_imp, memory_order_acquire);
    if (orig) orig(cb, _cmd);

    // Publish into the retained ring AFTER orig(commit) returns and BEFORE decrementing in_commit
    // so an evicted slot always sees Committed/Scheduled/Completed (never pre-commit NotEnqueued),
    // and enter_background waits for in_commit == 0 before snapshotting the ring.
    MTLCommandBufferStatus post_st = cb.status;
    if (post_st != MTLCommandBufferStatusCompleted && post_st != MTLCommandBufferStatusError) {
        uint32_t slot = atomic_fetch_add_explicit(&sp_gpu_ring_head, 1, memory_order_relaxed) & (SP_GPU_RING_SIZE - 1);
        void *old = atomic_exchange_explicit(&sp_gpu_ring[slot], (__bridge_retained void *)cb, memory_order_acq_rel);
        if (old) sp_gpu_retire_evicted(old);
    }

    uint64_t prev = atomic_fetch_sub_explicit(&sp_gpu_gate, SP_GPU_ONE_COMMIT, memory_order_release);
    if (sp_gpu_word_state(prev) != SP_GPU_ACTIVE && sp_gpu_word_in_commit(prev) == 1)
        sp_gpu_kick_waiters();
}

static id sp_gpu_next_drawable(id self, SEL _cmd) {
    while (sp_gpu_word_state(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) != SP_GPU_ACTIVE) {
        if (sp_gpu_is_main_thread()) {
            atomic_fetch_add_explicit(&sp_gpu_dropped_main_count, 1, memory_order_relaxed);
            return nil;
        }
        sp_gpu_park_worker();
    }
    sp_gpu_drawable_fn orig = (sp_gpu_drawable_fn)atomic_load_explicit(&sp_gpu_next_drawable_orig_imp, memory_order_acquire);
    if (!orig) return nil;
    spml_waits(YES);
    uint64_t t = sp_gpu_now_ns();
    id d = orig(self, _cmd);
    uint64_t nd_ns = sp_gpu_now_ns() - t;
    spml_waits(NO);
    sp_stats_drawable(nd_ns);
#if !defined(SP_GPU_TEST_HARNESS) && !defined(SP_ASIDE_TEST_HARNESS)
    if (d) sp_thermal_on_next_drawable(self, d, nd_ns);
    else sp_thermal_note_drawable_starvation();
#endif
    return d;
}

static void sp_gpu_hook_classes(Class cb_class, Class layer_class) {
    if (atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;
    if (!cb_class) return;

    Method m_commit = class_getInstanceMethod(cb_class, @selector(commit));
    if (!m_commit) return;
    Method m_enqueue = class_getInstanceMethod(cb_class, @selector(enqueue));
    Class lc = layer_class ?: NSClassFromString(@"CAMetalLayer");
    Method m_next = lc ? class_getInstanceMethod(lc, @selector(nextDrawable)) : NULL;

    // Publish all original IMPs with release semantics before swapping any method so concurrent
    // worker threads acquire valid IMPs on the very first call.
    atomic_store_explicit(&sp_gpu_commit_orig_imp, (void *)method_getImplementation(m_commit), memory_order_release);
    if (m_enqueue)
        atomic_store_explicit(&sp_gpu_enqueue_orig_imp, (void *)method_getImplementation(m_enqueue), memory_order_release);
    if (m_next)
        atomic_store_explicit(&sp_gpu_next_drawable_orig_imp, (void *)method_getImplementation(m_next), memory_order_release);

    method_setImplementation(m_commit, (IMP)sp_gpu_commit);
    if (m_enqueue) method_setImplementation(m_enqueue, (IMP)sp_gpu_enqueue);
    if (m_next) method_setImplementation(m_next, (IMP)sp_gpu_next_drawable);

    atomic_store_explicit(&sp_gpu_hooked, 1, memory_order_release);
    sp_gpu_say([NSString stringWithFormat:@"background gate attached to %s%s",
                class_getName(cb_class), m_next ? " + CAMetalLayer.nextDrawable" : ""]);
}

static void sp_gpu_hook_layer(CALayer *layer) {
    if (atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;
    id<MTLDevice> dev = [layer respondsToSelector:@selector(device)] ? [layer valueForKey:@"device"] : nil;
    if (!dev) dev = MTLCreateSystemDefaultDevice();
    if (!dev) return;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    if (!cb) return;
    sp_gpu_hook_classes(object_getClass(cb), object_getClass(layer));
#ifndef SP_GPU_TEST_HARNESS
    sp_aside_attach(dev);
#endif
}

static void sp_gpu_enter_background(void) {
    if (!atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;

#ifndef SP_GPU_TEST_HARNESS
    // Flush any deferred frame-paced drawables before draining the GPU so none present after
    // sceneDidEnterBackground: returns.
    sp_thermal_flush_for_background();
#endif

    uint64_t t0 = sp_gpu_now_ns();
    NSMutableArray<id<MTLCommandBuffer>> *snapshot = nil;

    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_word_state(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) != SP_GPU_ACTIVE) {
        pthread_mutex_unlock(&sp_gpu_lock);
        return;
    }
    atomic_store_explicit(&sp_gpu_parked_count, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_gpu_dropped_main_count, 0, memory_order_relaxed);
    if (!sp_gpu_gate_transition_state(&sp_gpu_gate, SP_GPU_ACTIVE, SP_GPU_DRAINING, false)) {
        pthread_mutex_unlock(&sp_gpu_lock);
        return;
    }

    // Wait briefly for in-flight enqueue calls and already-enqueued command buffers to reach commit.
    if (sp_gpu_drain_enqueue_ms > 0) {
        uint64_t deadline = sp_gpu_now_ns() + sp_gpu_drain_enqueue_ms * 1000000ULL;
        for (;;) {
            uint64_t w = atomic_load_explicit(&sp_gpu_gate, memory_order_acquire);
            if (sp_gpu_word_in_enqueue(w) == 0 && sp_gpu_word_open_enqueued(w) == 0) break;
            uint64_t now = sp_gpu_now_ns();
            if (now >= deadline) break;
            uint64_t rem_ms = (deadline - now + 999999ULL) / 1000000ULL;
            sp_gpu_wait_cond_ms_locked(rem_ms);
        }
    }

    sp_gpu_gate_transition_state(&sp_gpu_gate, SP_GPU_DRAINING, SP_GPU_PAUSED, false);

    // Wait for every thread already inside commit_orig to finish recording and exiting.
    if (sp_gpu_drain_commit_ms > 0) {
        uint64_t deadline = sp_gpu_now_ns() + sp_gpu_drain_commit_ms * 1000000ULL;
        for (;;) {
            uint64_t w = atomic_load_explicit(&sp_gpu_gate, memory_order_acquire);
            if (sp_gpu_word_in_commit(w) == 0) break;
            uint64_t now = sp_gpu_now_ns();
            if (now >= deadline) break;
            uint64_t rem_ms = (deadline - now + 999999ULL) / 1000000ULL;
            sp_gpu_wait_cond_ms_locked(rem_ms);
        }
    }

    // Snapshot and clear the 256-slot ring and any live-eviction overflow entries.
    snapshot = [NSMutableArray arrayWithCapacity:SP_GPU_RING_SIZE];
    if (sp_gpu_overflow.count > 0) {
        [snapshot addObjectsFromArray:sp_gpu_overflow];
        sp_gpu_overflow = nil;
    }
    for (uint32_t i = 0; i < SP_GPU_RING_SIZE; i++) {
        void *p = atomic_exchange_explicit(&sp_gpu_ring[i], NULL, memory_order_acq_rel);
        if (p) {
            id<MTLCommandBuffer> cb = (__bridge_transfer id<MTLCommandBuffer>)p;
            [snapshot addObject:cb];
        }
    }
    atomic_store_explicit(&sp_gpu_ring_head, 0, memory_order_relaxed);
    pthread_mutex_unlock(&sp_gpu_lock);

    NSMutableArray<id<MTLCommandBuffer>> *pending = [NSMutableArray arrayWithCapacity:snapshot.count];
    for (id<MTLCommandBuffer> cb in snapshot) {
        MTLCommandBufferStatus st = cb.status;
        if (st == MTLCommandBufferStatusCommitted || st == MTLCommandBufferStatusScheduled)
            [pending addObject:cb];
    }
    snapshot = nil;

    BOOL timed_out = NO;
    if (pending.count > 0) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(sp_gpu_drain_queue(), ^{
            @autoreleasepool {
                for (id<MTLCommandBuffer> cb in pending) {
                    [cb waitUntilCompleted];
                }
            }
            dispatch_semaphore_signal(done);
        });
        dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sp_gpu_wait_completed_ms * 1000000ULL));
        timed_out = dispatch_semaphore_wait(done, limit) != 0;
    }

    sp_gpu_drained = !timed_out &&
        sp_gpu_word_in_commit(atomic_load_explicit(&sp_gpu_gate, memory_order_acquire)) == 0;

    double elapsed_ms = (double)(sp_gpu_now_ns() - t0) / 1e6;
    sp_gpu_say([NSString stringWithFormat:@"paused for background (drained %lu in-flight buffer%s in %.1f ms%s)",
                (unsigned long)pending.count, pending.count == 1 ? "" : "s", elapsed_ms,
                timed_out ? ", drain timed out" : ""]);
#if !defined(SP_GPU_TEST_HARNESS) && !defined(SP_ASIDE_TEST_HARNESS)
    sp_hang_enter_background();
#endif
}

static void sp_gpu_enter_foreground(void) {
    if (!atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;
#ifndef SP_GPU_TEST_HARNESS
    // The memory set aside comes back first. While there's no room for it the gate stays closed, and this is
    // called again.
    if (!sp_aside_bring_back()) return;
#endif
    pthread_mutex_lock(&sp_gpu_lock);
    uint64_t w = atomic_load_explicit(&sp_gpu_gate, memory_order_acquire);
    int st = sp_gpu_word_state(w);
    if (st == SP_GPU_ACTIVE) {
        pthread_mutex_unlock(&sp_gpu_lock);
        return;
    }
    uint64_t parked = atomic_load_explicit(&sp_gpu_parked_count, memory_order_relaxed);
    uint64_t dropped = atomic_load_explicit(&sp_gpu_dropped_main_count, memory_order_relaxed);
    // Clear any leaked enqueued_open count (e.g. a buffer enqueued before background that was
    // discarded without committing) so subsequent commits stay on the lock-free fast path.
    sp_gpu_gate_transition_state(&sp_gpu_gate, st, SP_GPU_ACTIVE, true);
    pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);

#ifndef SP_GPU_TEST_HARNESS
    CFRunLoopWakeUp(CFRunLoopGetMain());
#endif
    NSString *drop_note = dropped ? [NSString stringWithFormat:@", %llu main-thread skipped", (unsigned long long)dropped] : @"";
    sp_gpu_say([NSString stringWithFormat:@"resumed for foreground (parked %llu worker call%s%@)",
                (unsigned long long)parked, parked == 1 ? "" : "s", drop_note]);
#if !defined(SP_GPU_TEST_HARNESS) && !defined(SP_ASIDE_TEST_HARNESS)
    sp_hang_enter_foreground();
#endif
}
