// SP_GPU_IDENT (spgpuident.m): which game starts tell the client that its GPU is Apple's. Foundation only, so the
// companion's tests (GpuIdentTests) run it on the Mac.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Before any of the client's code runs. `mode` is SP_GPU_IDENT's value: NULL, empty, or "0" does nothing and touches
// no file. "apple" uses it at every start, "ab" at every other one of this game, and "restore" puts the graphics
// settings from before the first such start back. YES: this start uses it. `build` names the app's and the
// client's builds: after two starts that failed, it stays off until that changes.
BOOL sp_gpu_ident_begin(NSString *home, NSString *flavor, const char *_Nullable mode, NSString *build, void (^log)(NSString *line));

// What became of a start that uses it. Each does nothing in one that doesn't.
void sp_gpu_ident_front(BOOL front);  // the app came to the front, or is leaving it
// Every `seconds` or so, with the frames presented so far: YES once it has been played normally (or isn't to be watched).
BOOL sp_gpu_ident_watch(uint64_t frames, double seconds);
void sp_gpu_ident_ended(BOOL wanted);  // the process ends by itself: YES when the game quit

NS_ASSUME_NONNULL_END
