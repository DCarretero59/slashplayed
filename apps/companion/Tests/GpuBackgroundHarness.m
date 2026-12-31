// Test-only macOS harness compiling production shims/appkit/spgpu.m verbatim so
// GpuBackgroundTests can deterministically exercise the 3-state background GPU gate
// (ACTIVE -> DRAINING -> PAUSED -> ACTIVE), in-flight command-buffer draining, already-enqueued
// drain safety, main-thread non-blocking safety, and the stats' looks at whole frames (spframe.m).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <os/log.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>

#define SP_GPU_TEST_HARNESS 1

static _Thread_local int sp_test_gpu_main_override = -1;

static BOOL sp_gpu_is_main_thread(void) {
    if (sp_test_gpu_main_override >= 0) return sp_test_gpu_main_override != 0;
    return pthread_main_np() != 0;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "../../../shims/appkit/spgpu.m"
static void spml_waits(BOOL begins) { (void)begins; }
#include "../../../shims/appkit/spframe.m"
#pragma clang diagnostic pop

#import "GpuBackgroundHarness.h"

@implementation SPTestGpuCommandBuffer {
    dispatch_semaphore_t _gpuDone;
    NSMutableArray<void (^)(id<MTLCommandBuffer>)> *_completedHandlers;
    os_unfair_lock _lock;
}

- (instancetype)initWithLabel:(NSString *)label {
    if ((self = [super init])) {
        _label = [label copy];
        _status = MTLCommandBufferStatusNotEnqueued;
        _gpuStart = 1.0;
        _gpuDone = dispatch_semaphore_create(0);
        _completedHandlers = [NSMutableArray new];
        _lock = OS_UNFAIR_LOCK_INIT;
    }
    return self;
}

- (CFTimeInterval)GPUStartTime { return self.gpuStart; }
- (CFTimeInterval)GPUEndTime { return self.gpuStart + self.gpuDuration; }
- (NSUInteger)completedHandlerCount { return _completedHandlers.count; }

- (void)enqueue {
    self.origEnqueueCalls += 1;
    if (self.status == MTLCommandBufferStatusNotEnqueued)
        self.status = MTLCommandBufferStatusEnqueued;
    if (self.onOrigEnqueue) self.onOrigEnqueue(self);
}

- (void)commit {
    self.origCommitCalls += 1;
    self.status = MTLCommandBufferStatusCommitted;
    if (self.onOrigCommit) self.onOrigCommit(self);
}

- (void)addCompletedHandler:(void (^)(id<MTLCommandBuffer>))block {
    self.completedHandlerAdds += 1;
    if (!block) return;
    os_unfair_lock_lock(&_lock);
    [_completedHandlers addObject:[block copy]];
    os_unfair_lock_unlock(&_lock);
}

- (void)waitUntilCompleted {
    self.waitCalls += 1;
    if (self.blockWaitUntilCompleted && self.status < MTLCommandBufferStatusCompleted) {
        dispatch_semaphore_wait(_gpuDone, DISPATCH_TIME_FOREVER);
    } else if (self.status < MTLCommandBufferStatusCompleted) {
        self.status = MTLCommandBufferStatusCompleted;
    }
}

- (void)finishGpuExecution {
    self.status = MTLCommandBufferStatusCompleted;
    NSArray<void (^)(id<MTLCommandBuffer>)> *handlers = nil;
    os_unfair_lock_lock(&_lock);
    handlers = [_completedHandlers copy];
    [_completedHandlers removeAllObjects];
    os_unfair_lock_unlock(&_lock);
    for (void (^block)(id<MTLCommandBuffer>) in handlers) {
        block((id<MTLCommandBuffer>)self);
    }
    dispatch_semaphore_signal(_gpuDone);
}

@end

@implementation SPTestGpuLayer

- (nullable id)nextDrawable {
    self.origNextDrawableCalls += 1;
    return [NSObject new];
}

@end

@implementation SPGpuBackgroundHarness

+ (void)resetWithDrainEnqueueMs:(uint64_t)enqueueMs
                  drainCommitMs:(uint64_t)commitMs
                waitCompletedMs:(uint64_t)waitMs {
    pthread_mutex_lock(&sp_gpu_lock);
    atomic_store_explicit(&sp_gpu_gate, SP_GPU_ACTIVE, memory_order_release);
    atomic_store_explicit(&sp_gpu_parked_count, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_gpu_dropped_main_count, 0, memory_order_relaxed);
    for (uint32_t i = 0; i < SP_GPU_RING_SIZE; i++) {
        void *p = atomic_exchange_explicit(&sp_gpu_ring[i], NULL, memory_order_acq_rel);
        if (p) CFRelease(p);
    }
    atomic_store_explicit(&sp_gpu_ring_head, 0, memory_order_relaxed);
    sp_gpu_overflow = nil;
    sp_gpu_drain_enqueue_ms = enqueueMs;
    sp_gpu_drain_commit_ms = commitMs;
    sp_gpu_wait_completed_ms = waitMs;
    pthread_cond_broadcast(&sp_gpu_cond);
    pthread_mutex_unlock(&sp_gpu_lock);

    atomic_store_explicit(&sp_stats_cbs, 0, memory_order_relaxed);
    sp_test_gpu_main_override = -1;
}

+ (void)installHooks {
    sp_gpu_hook_classes(SPTestGpuCommandBuffer.class, SPTestGpuLayer.class);
}

+ (void)enterBackground {
    sp_gpu_enter_background();
}

+ (void)enterForeground {
    sp_gpu_enter_foreground();
}

+ (NSUInteger)releaseCompleted {
    return sp_gpu_release_completed();
}

+ (BOOL)isPaused {
    return sp_gpu_is_paused();
}

+ (uint64_t)recordedCommitCount {
    return atomic_load_explicit(&sp_stats_cbs, memory_order_relaxed);
}

+ (void)startLook {
    sp_look_arm();
}

+ (double)gpuBusyShareOfLook {
    spf_gpu g = {0};
    return sp_look_take(&g) ? g.busy / g.window : -1;
}

+ (void)presentWithCommandBuffer:(SPTestGpuCommandBuffer *)cb {
    sp_frame_present((id<MTLCommandBuffer>)cb, sp_frame_now(), 0);
}

+ (uint64_t)parkedWorkerCount {
    return atomic_load_explicit(&sp_gpu_parked_count, memory_order_acquire);
}

+ (uint64_t)droppedMainCount {
    return atomic_load_explicit(&sp_gpu_dropped_main_count, memory_order_acquire);
}

+ (void)setSimulateMainThreadForCurrentThread:(BOOL)isMain {
    sp_test_gpu_main_override = isMain ? 1 : 0;
}

@end
