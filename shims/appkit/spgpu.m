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
// Three-state gate (ACTIVE -> DRAINING -> PAUSED -> ACTIVE) hooked on the concrete MTLCommandBuffer
// class's enqueue/commit and CAMetalLayer's nextDrawable:
// - ACTIVE: normal foreground execution; commits record into a small 64-slot ring (zero per-CB
//   allocations) and invoke sampled GPU stats.
// - DRAINING (start of sceneDidEnterBackground:): blocks new enqueue/nextDrawable/un-enqueued
//   commits while allowing any already-enqueued command buffer to commit so its command queue does
//   not stall behind it, then transitions to PAUSED and waits for in-flight commit calls to exit.
// - PAUSED (before sceneDidEnterBackground: returns): drains every still-running command buffer
//   from the ring with a bounded waitUntilCompleted timeout, parks worker-thread GPU calls on a
//   condition variable, and keeps spuikit.m's main thread parked in UIKit's run loop (so the client
//   main thread can never deadlock waiting on a parked render worker, and sceneWillEnterForeground:
//   is always delivered immediately).
// - ACTIVE (sceneWillEnterForeground: / sceneDidBecomeActive:): wakes all parked worker threads and
//   wakes UIKit's run loop to hand control back to the client seamlessly.

#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>

enum {
    SP_GPU_ACTIVE = 0,
    SP_GPU_DRAINING = 1,
    SP_GPU_PAUSED = 2,
};

#define SP_GPU_RING_SIZE 64

typedef void (*sp_gpu_void_fn)(id, SEL);
typedef id (*sp_gpu_drawable_fn)(id, SEL);

static void sp_stats_record_commit(id<MTLCommandBuffer> cb);  // spstats.m

static pthread_mutex_t sp_gpu_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sp_gpu_cond = PTHREAD_COND_INITIALIZER;
static int sp_gpu_state = SP_GPU_ACTIVE;
static _Atomic int sp_gpu_state_fast = SP_GPU_ACTIVE;
static _Atomic int sp_gpu_hooked = 0;
static int sp_gpu_in_enqueue = 0;
static int sp_gpu_enqueued_open = 0;
static int sp_gpu_in_commit = 0;
static uint64_t sp_gpu_parked_count = 0;
static uint64_t sp_gpu_dropped_main_count = 0;
static id<MTLCommandBuffer> sp_gpu_ring[SP_GPU_RING_SIZE];
static unsigned sp_gpu_ring_head = 0;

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
           atomic_load_explicit(&sp_gpu_state_fast, memory_order_acquire) != SP_GPU_ACTIVE;
}

static void sp_gpu_wait_cond_ms_locked(uint64_t timeout_ms) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t nsec = (uint64_t)ts.tv_nsec + (timeout_ms % 1000) * 1000000ULL;
    ts.tv_sec += (time_t)(timeout_ms / 1000 + nsec / 1000000000ULL);
    ts.tv_nsec = (long)(nsec % 1000000000ULL);
    pthread_cond_timedwait(&sp_gpu_cond, &sp_gpu_lock, &ts);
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
    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_state != SP_GPU_ACTIVE) {
        if (sp_gpu_is_main_thread()) {
            sp_gpu_dropped_main_count++;
            pthread_mutex_unlock(&sp_gpu_lock);
            return;
        }
        sp_gpu_parked_count++;
        while (sp_gpu_state != SP_GPU_ACTIVE)
            pthread_cond_wait(&sp_gpu_cond, &sp_gpu_lock);
    }
    sp_gpu_in_enqueue++;
    if (was_not_enqueued) sp_gpu_enqueued_open++;
    pthread_mutex_unlock(&sp_gpu_lock);

    sp_gpu_void_fn orig = (sp_gpu_void_fn)atomic_load_explicit(&sp_gpu_enqueue_orig_imp, memory_order_acquire);
    if (orig) orig(cb, _cmd);

    pthread_mutex_lock(&sp_gpu_lock);
    sp_gpu_in_enqueue--;
    if (sp_gpu_in_enqueue == 0 && sp_gpu_state != SP_GPU_ACTIVE)
        pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);
}

static void sp_gpu_commit(id<MTLCommandBuffer> cb, SEL _cmd) {
    BOOL was_enqueued = NO;
    // Check status outside sp_gpu_lock when open explicitly-enqueued buffers exist or while draining.
    if (atomic_load_explicit(&sp_gpu_state_fast, memory_order_acquire) == SP_GPU_DRAINING) {
        was_enqueued = ([cb status] == MTLCommandBufferStatusEnqueued);
    }
    pthread_mutex_lock(&sp_gpu_lock);
    if (!was_enqueued && sp_gpu_enqueued_open > 0) {
        pthread_mutex_unlock(&sp_gpu_lock);
        was_enqueued = ([cb status] == MTLCommandBufferStatusEnqueued);
        pthread_mutex_lock(&sp_gpu_lock);
    }
    BOOL draining_enqueued = NO;
    for (;;) {
        if (sp_gpu_state == SP_GPU_ACTIVE) break;
        if (sp_gpu_state == SP_GPU_DRAINING) {
            if (!was_enqueued) {
                pthread_mutex_unlock(&sp_gpu_lock);
                was_enqueued = ([cb status] == MTLCommandBufferStatusEnqueued);
                pthread_mutex_lock(&sp_gpu_lock);
            }
            if (was_enqueued && sp_gpu_state == SP_GPU_DRAINING) {
                draining_enqueued = YES;
                break;
            }
            if (sp_gpu_state == SP_GPU_ACTIVE) break;
        }
        if (sp_gpu_is_main_thread()) {
            sp_gpu_dropped_main_count++;
            pthread_mutex_unlock(&sp_gpu_lock);
            return;
        }
        sp_gpu_parked_count++;
        while (sp_gpu_state != SP_GPU_ACTIVE)
            pthread_cond_wait(&sp_gpu_cond, &sp_gpu_lock);
        break;
    }
    if (was_enqueued && sp_gpu_enqueued_open > 0) {
        sp_gpu_enqueued_open--;
        if (sp_gpu_enqueued_open == 0 && sp_gpu_state == SP_GPU_DRAINING)
            pthread_cond_broadcast(&sp_gpu_cond);
    }
    sp_gpu_in_commit++;
    unsigned slot = sp_gpu_ring_head++ & (SP_GPU_RING_SIZE - 1);
    id<MTLCommandBuffer> evicted = sp_gpu_ring[slot];
    sp_gpu_ring[slot] = cb;
    BOOL record_stats = !draining_enqueued;
    pthread_mutex_unlock(&sp_gpu_lock);
    evicted = nil;  // Release outside sp_gpu_lock.

    if (record_stats) sp_stats_record_commit(cb);
    sp_gpu_void_fn orig = (sp_gpu_void_fn)atomic_load_explicit(&sp_gpu_commit_orig_imp, memory_order_acquire);
    if (orig) orig(cb, _cmd);

    pthread_mutex_lock(&sp_gpu_lock);
    sp_gpu_in_commit--;
    if (sp_gpu_in_commit == 0 && sp_gpu_state != SP_GPU_ACTIVE)
        pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);
}

static id sp_gpu_next_drawable(id self, SEL _cmd) {
    if (atomic_load_explicit(&sp_gpu_state_fast, memory_order_acquire) != SP_GPU_ACTIVE) {
        pthread_mutex_lock(&sp_gpu_lock);
        if (sp_gpu_state != SP_GPU_ACTIVE) {
            if (sp_gpu_is_main_thread()) {
                sp_gpu_dropped_main_count++;
                pthread_mutex_unlock(&sp_gpu_lock);
                return nil;
            }
            sp_gpu_parked_count++;
            while (sp_gpu_state != SP_GPU_ACTIVE)
                pthread_cond_wait(&sp_gpu_cond, &sp_gpu_lock);
        }
        pthread_mutex_unlock(&sp_gpu_lock);
    }
    sp_gpu_drawable_fn orig = (sp_gpu_drawable_fn)atomic_load_explicit(&sp_gpu_next_drawable_orig_imp, memory_order_acquire);
    return orig ? orig(self, _cmd) : nil;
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
}

static void sp_gpu_enter_background(void) {
    if (!atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;

#ifndef SP_GPU_TEST_HARNESS
    // Flush any deferred frame-paced drawables before draining the GPU so none present after
    // sceneDidEnterBackground: returns.
    sp_thermal_flush_for_background();
#endif

    uint64_t t0 = sp_gpu_now_ns();
    id<MTLCommandBuffer> snap[SP_GPU_RING_SIZE];
    int snap_count = 0;

    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_state != SP_GPU_ACTIVE) {
        pthread_mutex_unlock(&sp_gpu_lock);
        return;
    }
    sp_gpu_state = SP_GPU_DRAINING;
    atomic_store_explicit(&sp_gpu_state_fast, SP_GPU_DRAINING, memory_order_release);
    sp_gpu_parked_count = 0;
    sp_gpu_dropped_main_count = 0;

    // Wait briefly for in-flight enqueue calls and already-enqueued command buffers to reach commit.
    if ((sp_gpu_in_enqueue > 0 || sp_gpu_enqueued_open > 0) && sp_gpu_drain_enqueue_ms > 0) {
        uint64_t deadline = sp_gpu_now_ns() + sp_gpu_drain_enqueue_ms * 1000000ULL;
        while (sp_gpu_in_enqueue > 0 || sp_gpu_enqueued_open > 0) {
            uint64_t now = sp_gpu_now_ns();
            if (now >= deadline) break;
            uint64_t rem_ms = (deadline - now + 999999ULL) / 1000000ULL;
            sp_gpu_wait_cond_ms_locked(rem_ms);
        }
    }

    sp_gpu_state = SP_GPU_PAUSED;
    atomic_store_explicit(&sp_gpu_state_fast, SP_GPU_PAUSED, memory_order_release);

    // Wait for every thread already inside commit_orig to finish recording and exiting.
    if (sp_gpu_in_commit > 0 && sp_gpu_drain_commit_ms > 0) {
        uint64_t deadline = sp_gpu_now_ns() + sp_gpu_drain_commit_ms * 1000000ULL;
        while (sp_gpu_in_commit > 0) {
            uint64_t now = sp_gpu_now_ns();
            if (now >= deadline) break;
            uint64_t rem_ms = (deadline - now + 999999ULL) / 1000000ULL;
            sp_gpu_wait_cond_ms_locked(rem_ms);
        }
    }

    // Snapshot and clear the ring under the lock so no CB references linger in background memory.
    for (int i = 0; i < SP_GPU_RING_SIZE; i++) {
        if (sp_gpu_ring[i]) {
            snap[snap_count++] = sp_gpu_ring[i];
            sp_gpu_ring[i] = nil;
        }
    }
    sp_gpu_ring_head = 0;
    pthread_mutex_unlock(&sp_gpu_lock);

    NSMutableArray<id<MTLCommandBuffer>> *pending = [NSMutableArray arrayWithCapacity:(NSUInteger)snap_count];
    for (int i = 0; i < snap_count; i++) {
        MTLCommandBufferStatus st = snap[i].status;
        if (st == MTLCommandBufferStatusCommitted || st == MTLCommandBufferStatusScheduled)
            [pending addObject:snap[i]];
        snap[i] = nil;
    }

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

    double elapsed_ms = (double)(sp_gpu_now_ns() - t0) / 1e6;
    sp_gpu_say([NSString stringWithFormat:@"paused for background (drained %lu in-flight buffer%s in %.1f ms%s)",
                (unsigned long)pending.count, pending.count == 1 ? "" : "s", elapsed_ms,
                timed_out ? ", drain timed out" : ""]);
}

static void sp_gpu_enter_foreground(void) {
    if (!atomic_load_explicit(&sp_gpu_hooked, memory_order_acquire)) return;
    pthread_mutex_lock(&sp_gpu_lock);
    if (sp_gpu_state == SP_GPU_ACTIVE) {
        pthread_mutex_unlock(&sp_gpu_lock);
        return;
    }
    uint64_t parked = sp_gpu_parked_count;
    uint64_t dropped = sp_gpu_dropped_main_count;
    sp_gpu_state = SP_GPU_ACTIVE;
    atomic_store_explicit(&sp_gpu_state_fast, SP_GPU_ACTIVE, memory_order_release);
    pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);

#ifndef SP_GPU_TEST_HARNESS
    CFRunLoopWakeUp(CFRunLoopGetMain());
#endif
    NSString *drop_note = dropped ? [NSString stringWithFormat:@", %llu main-thread skipped", (unsigned long long)dropped] : @"";
    sp_gpu_say([NSString stringWithFormat:@"resumed for foreground (parked %llu worker call%s%@)",
                (unsigned long long)parked, parked == 1 ? "" : "s", drop_note]);
}
