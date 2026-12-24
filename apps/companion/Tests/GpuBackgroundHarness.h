#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

NS_ASSUME_NONNULL_BEGIN

/// Fake command buffer for deterministic background Metal GPU gate testing against production
/// shims/appkit/spgpu.m.
@interface SPTestGpuCommandBuffer : NSObject
@property (nonatomic, copy) NSString *label;
@property (atomic) MTLCommandBufferStatus status;
@property (atomic) BOOL blockWaitUntilCompleted;
@property (atomic) int waitCalls;
@property (atomic) int origEnqueueCalls;
@property (atomic) int origCommitCalls;
@property (atomic) int completedHandlerAdds;
@property (atomic) CFTimeInterval gpuDuration;
@property (nonatomic, copy, nullable) void (^onOrigCommit)(SPTestGpuCommandBuffer *cb);
@property (nonatomic, copy, nullable) void (^onOrigEnqueue)(SPTestGpuCommandBuffer *cb);

- (instancetype)initWithLabel:(NSString *)label;
- (void)enqueue;
- (void)commit;
- (void)waitUntilCompleted;
- (void)addCompletedHandler:(void (^)(id<MTLCommandBuffer>))block;
- (void)finishGpuExecution;
@end

/// Fake CAMetalLayer-like object exposing `nextDrawable` for background gating verification.
@interface SPTestGpuLayer : NSObject
@property (atomic) int origNextDrawableCalls;
- (nullable id)nextDrawable;
@end

/// Direct macOS harness compiling production shims/appkit/spgpu.m verbatim.
@interface SPGpuBackgroundHarness : NSObject
+ (void)resetWithDrainEnqueueMs:(uint64_t)enqueueMs
                  drainCommitMs:(uint64_t)commitMs
                waitCompletedMs:(uint64_t)waitMs;
+ (void)installHooks;
+ (void)enterBackground;
+ (void)enterForeground;
+ (NSUInteger)releaseCompleted;
+ (BOOL)isPaused;
+ (uint64_t)recordedCommitCount;
+ (uint64_t)sampledCompletedHandlerCount;
+ (uint64_t)parkedWorkerCount;
+ (uint64_t)droppedMainCount;
+ (void)setSimulateMainThreadForCurrentThread:(BOOL)isMain;
+ (void)recordSampledStatsForCommandBuffer:(SPTestGpuCommandBuffer *)cb;
@end

NS_ASSUME_NONNULL_END
