// The test itself (coretest.m), without a screen: main.m has one on iOS, and is a command-line tool on the Mac.
#import <Foundation/Foundation.h>
#import <QuartzCore/CAMetalLayer.h>

@interface CTOptions : NSObject
@property CAMetalLayer *layer;     // what the presenter draws to; the display links need it on screen
@property NSString *build;         // "game mode" or "plain"
@property NSString *only;          // nil: the whole test; else the cases whose names hold it, and the baseline ("baseline": just that)
@property double slot;             // seconds a case, 3.2
@property double soak, tail;       // seconds of the baseline before the cases, and of it with the GPU idle after, 25 and 12
@property int rounds;              // 3
@property (copy) NSString *(^facts)(void);          // the thermal state and the rest, as one line; called on the test's thread
@property (copy) void (^progress)(double done, NSString *what);
@end

// Runs it on the calling thread, which mustn't be the one with the screen. Returns the report. Never longer than CT_LONGEST.
#define CT_LONGEST 236.0
NSString *ct_run(CTOptions *o);
void ct_stop(void);  // from any thread: ends the case being run, and reports what there is
