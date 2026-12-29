// coretest's screen: a button to start it (and one for a short run), how far it is, and the report, which also goes to Documents (the Files app shows it).
// On the Mac it's a command-line tool that prints the report. Both take -rounds, -slot, -soak, -tail, and -only as
// launch arguments, for trying it out.
#import "coretest.h"
#import <Metal/Metal.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <mach/task_policy.h>
#include <notify.h>
#include <sys/sysctl.h>

static NSString *mode(const char *name) {  // one of iOS's mode switches, as its notification's state
    int token;
    uint64_t v = 0;
    if (notify_register_check(name, &token)) return @"?";
    bool bad = notify_get_state(token, &v);
    notify_cancel(token);
    return bad ? @"?" : [NSString stringWithFormat:@"%llu", v];
}
static NSString *system_facts(void) {
    NSProcessInfo *p = NSProcessInfo.processInfo;
    char model[64] = "?";
    size_t n = sizeof model;
#if TARGET_OS_OSX
    sysctlbyname("hw.model", model, &n, NULL, 0);
#else
    sysctlbyname("hw.machine", model, &n, NULL, 0);
#endif
    return [NSString stringWithFormat:@"%s %@, thermal %@, low power %@, console mode %@, sustained execution %@, performance profile %@", model,
            p.operatingSystemVersionString, @[@"nominal", @"fair", @"serious", @"critical"][MIN((NSUInteger)p.thermalState, 3u)], p.lowPowerModeEnabled ? @"on" : @"off",
            mode("com.apple.system.console_mode_changed"), mode("com.apple.system.sustained_execution_mode_changed"), mode("com.apple.system.performance_profile_changed")];
}
static CTOptions *options(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    double (^given)(NSString *, double) = ^(NSString *key, double usual) { return [d objectForKey:key] ? [d doubleForKey:key] : usual; };
    CTOptions *o = [CTOptions new];
    o.rounds = (int)given(@"rounds", 3), o.slot = given(@"slot", 3.2), o.soak = given(@"soak", 25), o.tail = given(@"tail", 12);
    o.only = [d stringForKey:@"only"];
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = MTLCreateSystemDefaultDevice();
    l.pixelFormat = MTLPixelFormatBGRA8Unorm;
    l.drawableSize = CGSizeMake(1280, 720);
    o.layer = l;
    return o;
}

#if TARGET_OS_OSX

int main(void) {
    @autoreleasepool {
        // A foreground app's part, which user-interactive counts for less without: base priority 31, not 47.
        task_category_policy_data_t role = {TASK_FOREGROUND_APPLICATION};
        if (task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&role, TASK_CATEGORY_POLICY_COUNT))
            fprintf(stderr, "no foreground role: user-interactive won't be what it is in an app\n");
        CTOptions *o = options();
        o.build = @"Mac";
        o.facts = ^{ return system_facts(); };
        o.progress = ^(double done, NSString *what) { fprintf(stderr, "\r%3.0f%% %-60s", done * 100, what.UTF8String); };
        __block NSString *report;
        // The main thread keeps a run loop going, as an app's does; the test has a thread of its own.
        [NSThread detachNewThreadWithBlock:^{
            NSString *r = ct_run(o);
            dispatch_async(dispatch_get_main_queue(), ^{ report = r, CFRunLoopStop(CFRunLoopGetMain()); });
        }];
        while (!report) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1, false);
        fprintf(stderr, "\n");
        puts(report.UTF8String);
        return [report containsString:@"FAIL"];
    }
}

#else
#import <UIKit/UIKit.h>

@interface CTController : UIViewController
@end
@implementation CTController {
    UIButton *_button, *_short;
    UILabel *_status;
    UIProgressView *_bar;
    UILabel *_report;  // in a scroll view: a table mustn't wrap
    UIView *_picture;
    CTOptions *_options;
    BOOL _running, _left;
}
- (NSString *)facts {  // the screen's and the battery's are UIKit's, so on its thread
    __block NSString *mine;
    void (^read)(void) = ^{
        UIDevice *d = UIDevice.currentDevice;
        d.batteryMonitoringEnabled = YES;
        mine = [NSString stringWithFormat:@"battery %.0f%% %@, brightness %.0f%%", d.batteryLevel * 100,
                @[@"?", @"unplugged", @"charging", @"full"][MIN((NSUInteger)d.batteryState, 3u)], self.view.window.screen.brightness * 100];
    };
    if (NSThread.isMainThread) read(); else dispatch_sync(dispatch_get_main_queue(), read);
    return [NSString stringWithFormat:@"%@, %@", system_facts(), mine];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _options = options();
    _options.build = NSBundle.mainBundle.infoDictionary[@"CTBuild"];
    _picture = [UIView new];
    [_picture.layer addSublayer:_options.layer];
    _button = [UIButton buttonWithConfiguration:UIButtonConfiguration.filledButtonConfiguration primaryAction:
               [UIAction actionWithTitle:@"Start (4 minutes)" image:nil identifier:nil handler:^(__unused UIAction *a) { [self start:NO]; }]];
    // For the two builds in turn, since what Game Mode does can't be a case: a minute each, so heat gets no say.
    _short = [UIButton buttonWithConfiguration:UIButtonConfiguration.grayButtonConfiguration primaryAction:
              [UIAction actionWithTitle:@"Baseline only (1 minute)" image:nil identifier:nil handler:^(__unused UIAction *a) { [self start:YES]; }]];
    _status = [UILabel new];
    _status.numberOfLines = 0;
    _status.text = [NSString stringWithFormat:@"Core test, %@ build. Keep it open and don't touch the screen.", _options.build];
    _bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _report = [UILabel new];
    _report.numberOfLines = 0;
    _report.lineBreakMode = NSLineBreakByClipping;
    _report.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
    _report.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [UIScrollView new];
    [scroll addSubview:_report];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_status, _button, _short, _bar, _picture, scroll]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:12], [stack.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12], [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [_picture.heightAnchor constraintEqualToConstant:60],
        [_report.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor], [_report.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [_report.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [_report.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor]]];
    // A case in the background would measure nothing.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
                                                usingBlock:^(__unused NSNotification *n) { if (self->_running) self->_left = YES, ct_stop(); }];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _options.layer.frame = _picture.bounds;
}
- (void)start:(BOOL)onlyBaseline {
    if (_running) return;
    _options.only = onlyBaseline ? @"baseline" : [NSUserDefaults.standardUserDefaults stringForKey:@"only"];
    _running = YES, _left = NO;
    _button.enabled = _short.enabled = NO;
    _report.text = @"";
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    __weak CTController *weak = self;
    _options.facts = ^{ return [weak facts]; };
    _options.progress = ^(double done, NSString *what) {
        dispatch_async(dispatch_get_main_queue(), ^{ [weak show:what done:done]; });
    };
    CTOptions *o = _options;
    [NSThread detachNewThreadWithBlock:^{
        NSString *report = ct_run(o);
        dispatch_async(dispatch_get_main_queue(), ^{ [weak finish:report]; });
    }];
}
- (void)show:(NSString *)what done:(double)done {
    _bar.progress = (float)done;
    _status.text = what;
}
- (void)finish:(NSString *)report {
    _running = NO;
    _button.enabled = _short.enabled = YES;
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *name = [NSString stringWithFormat:@"coretest-%@-%@.txt", [_options.build stringByReplacingOccurrencesOfString:@" " withString:@"-"], [f stringFromDate:NSDate.date]];
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSError *err;
    BOOL kept = [report writeToURL:[documents URLByAppendingPathComponent:name] atomically:YES encoding:NSUTF8StringEncoding error:&err];
    _status.text = [NSString stringWithFormat:@"%@ %@", _left ? @"Stopped: the app was left. Start it again." : [report containsString:@"FAIL"] ? @"Failed." : @"Done.",
                    kept ? [@"Saved as " stringByAppendingString:name] : [NSString stringWithFormat:@"NOT SAVED: %@", err.localizedDescription]];
    _report.text = report;
}
@end

@interface CTScene : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end
@implementation CTScene
- (void)scene:(UIScene *)scene willConnectToSession:(__unused UISceneSession *)session options:(__unused UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [CTController new];
    [self.window makeKeyAndVisible];
}
@end
@interface CTApp : UIResponder <UIApplicationDelegate>
@end
@implementation CTApp
- (UISceneConfiguration *)application:(__unused UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)session options:(__unused UISceneConnectionOptions *)options {
    UISceneConfiguration *c = [UISceneConfiguration configurationWithName:nil sessionRole:session.role];
    c.delegateClass = CTScene.class;
    return c;
}
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(CTApp.class)); }
}
#endif
