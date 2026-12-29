#import <Foundation/Foundation.h>
#import "../../../shims/appkit/spthermal.h"

NS_ASSUME_NONNULL_BEGIN

/// Fake MTLDrawable for exercising production shims/appkit/spthermal.m scheduling, FIFO deferral,
/// live uncap re-drain, and single-atomic interception flag transitions on macOS.
@interface SPTestThermalDrawable : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, strong, nullable) id layer;
@property (nonatomic) double presentedTime;
@property (nonatomic, copy, nullable) void (^onRespondsToAddPresented)(void);
@property (nonatomic, copy, nullable) void (^onPresent)(NSString *label, NSString *selectorName, int interceptActiveNow);
- (instancetype)initWithLabel:(NSString *)label layer:(nullable id)layer;
- (void)completePresentedAtTime:(double)presentedTime;
@end

/// Fake MTLCommandBuffer capturing addScheduledHandler: blocks so tests drive Metal schedule order
/// deterministically without sleeps or race timing assumptions.
@interface SPTestThermalCommandBuffer : NSObject
@property (nonatomic) NSUInteger status;
@property (nonatomic) double GPUEndTime;
- (void)fireScheduled;
@end

/// Direct macOS test harness over production shims/appkit/spthermal.m (compiled verbatim with
/// minimal UIKit display-Hz stubs).
@interface SPThermalRuntimeHarness : NSObject
+ (void)resetWithDisplayHz:(NSInteger)hz;
+ (void)resetWithDisplayHz:(NSInteger)hz isPhone:(BOOL)isPhone phoneHighRefresh:(BOOL)phoneHighRefresh;
/// What spthermal.m last asked the screen for: 40, or 0 for no wish.
+ (int)screenRateWanted;
+ (void)setLowPowerMode:(BOOL)enabled;
+ (int)lowPowerCapped;
+ (void)attachLayer:(id)layer;
+ (void)detachLayer:(id)layer;
+ (void)applyUserFpsCap:(int)cap;
+ (void)applySaverEnabled:(BOOL)enabled;
+ (BOOL)interceptPresentCommandBuffer:(SPTestThermalCommandBuffer *)cb
                             drawable:(SPTestThermalDrawable *)drawable
                                 mode:(sp_thermal_present_mode)mode
                     explicitDuration:(BOOL)explicitDur
                                value:(double)value;
+ (void)quickStatusWithUserCap:(int *)userCapOut
                       saverOn:(int *)saverOnOut
                  effectiveFps:(int *)effectiveFpsOut
                    thermalCap:(int *)thermalCapOut
                      inactive:(int *)inactiveOut
                        capEnv:(int *)capEnvOut
                      saverEnv:(int *)saverEnvOut
                       options:(int *)optionsOut
                      capacity:(int)optionsCapacity
                   optionCount:(int *)optionCountOut;
+ (int)interceptActiveFlag;
+ (int)capPacingActiveFlag;
+ (int)capQueueHoldingFlag;
+ (int)pacerDisabledFlag;
+ (sp_thermal_pacer_disable_reason)pacerDisableReason;
+ (int)inflightDrawables;
+ (int)deferredCount;
+ (int)effectiveFps;
+ (double)nowSeconds;
+ (void)flushPresentQueue;
+ (void)flushForBackground;

// Start-of-frame cap pacer test hooks
+ (void)setVirtualClockEnabled:(BOOL)enabled;
+ (void)setVirtualTimeSeconds:(double)seconds;
+ (void)advanceVirtualTimeSeconds:(double)delta;
+ (void)setSleepOvershootSeconds:(double)overshoot;
+ (void)setLoadingPresented:(BOOL)presented;
+ (void)setGpuPaused:(BOOL)paused;
+ (void)setInUIKit:(BOOL)inUIKit;
+ (void)setCapQueueMode:(sp_thermal_cap_queue_mode)mode;
+ (void)onNextDrawable:(id)drawable layer:(id)layer waitSeconds:(double)waitSeconds;
+ (void)paceFrameStart;
+ (void)noteDrawableStarvation;
+ (int)sleepCount;
+ (double)lastSleepSeconds;
+ (double)totalSleepSeconds;
+ (void)resetSleepStats;
+ (nullable NSString *)takeLatencyLine;
+ (nullable NSString *)takeShownLine;
/// What the pool's rules (sppool.m) were told since the reset: "120 frames, 60 late, 40 fps".
+ (NSString *)poolFrames;

// Automatic 60 <-> 40 fps test hooks
+ (void)setInstructionsReadable:(BOOL)readable;
+ (void)setInstructions:(uint64_t)instructions;
+ (void)addMillionsOfInstructions:(double)millions;
+ (void)notePresentGapNs:(uint64_t)gapNs;
+ (void)autoTickWithTotalFrames:(uint64_t)totalFrames activeMode:(BOOL)activeMode;
+ (int)autoWantedFlag;
+ (int)autoCurrentRate;
+ (double)autoReturnWaitSeconds;
@end

NS_ASSUME_NONNULL_END
