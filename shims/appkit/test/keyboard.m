// The on-screen keyboard's hidden text input, spkeyboard.m itself, on the Mac: built for Mac Catalyst (wait.m
// says how; add -framework CoreGraphics -framework GameController), brought up both ways it is in the game. No keyboard shows and
// no app runs: this checks what the view tells UIKit, and what its edits send the game.
//   ./keyboard <login|chat>       # exits 1 with a line on stdout when the case fails
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <os/log.h>
#include <unistd.h>

// What spkeyboard.m uses of the shim's other files, made up.
enum { SPKeyDown = 10, SPKeyUp = 11 };
enum { SPShift = 1 << 17, SPControl = 1 << 18, SPOption = 1 << 19, SPCommand = 1 << 20, SPFunction = 1 << 23 };
@interface SPEvent : NSObject {
@public
    NSUInteger type, modifierFlags;
    unsigned short keyCode;
    NSString *characters, *charactersIgnoringModifiers;
    uint64_t pasteSeq;
}
@end
@implementation SPEvent
@end

static int warmViewsAdded;
static UIView *lastWarmView;
static int hostBecomeFRCount;

@interface SPInputView : UIView
@end
@implementation SPInputView
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)becomeFirstResponder {
    hostBecomeFRCount++;
    return [super becomeFirstResponder];
}
- (void)didAddSubview:(UIView *)subview {
    [super didAddSubview:subview];
    if ([NSStringFromClass(subview.class) isEqualToString:@"SPKeyboardWarmView"]) {
        warmViewsAdded++;
        lastWarmView = subview;
    }
}
@end

// The Mac running this has a keyboard, which would keep the on-screen one away unless stubbed.
static id fakeCoalescedKeyboard;
@interface SPNoKeyboard : NSObject
@end
@implementation SPNoKeyboard
+ (id)coalescedKeyboard { return fakeCoalescedKeyboard; }
@end

static BOOL fakeMemoryPressure;
static BOOL sp_memory_under_pressure(void) { return fakeMemoryPressure; }

static BOOL fakeAppActive = YES;
#define SP_KB_WARM_APP_ACTIVE(host) (fakeAppActive)

#ifndef SP_KEYBOARD_TEST_NO_MAIN
// A UIWindow needs an app; spkeyboard.m only asks the game's for its view.
@interface SPTestWindow : NSObject
@property UIViewController *rootViewController;
@end
@implementation SPTestWindow
@end
static SPTestWindow *sp_window;
#else
static UIWindow *sp_window;
#endif
static NSMutableArray *sp_events;
static NSMutableString *box;  // what the game's text box holds after the presses it got
static int postedEvents;
static int hoverOpenCalls;
static int hudZoomedTrueCalls;
static SPEvent *sp_event(NSUInteger type) {
    SPEvent *e = [SPEvent new];
    e->type = type;
    return e;
}
static void sp_post_quiet(SPEvent *e) {
    postedEvents++;
    if (e->type != SPKeyDown) return;
    if (e->keyCode != 0x33) [box appendString:e->characters];
    else if (box.length) [box deleteCharactersInRange:NSMakeRange(box.length - 1, 1)];
}
static unichar sp_function_char(unsigned short mac) { return 0; }
static NSString *sp_clipboard_kept_if_unchanged(NSInteger count) { return nil; }
static CGRect sp_game_rect(void) { return sp_window.rootViewController.view.bounds; }
static void sp_hover_note_activity(void) {}
static void sp_hover_set_keyboard_open(BOOL open) {
    if (open) hoverOpenCalls++;
}
static void sp_hud_set_kb_button(UIButton *button) {}
static void sp_hud_set_keyboard_zoomed(BOOL zoomed) {
    if (zoomed) hudZoomedTrueCalls++;
}
#define GCKeyboard SPNoKeyboard
#include "../spkeyboard.m"
#undef GCKeyboard

#ifndef SP_KEYBOARD_TEST_NO_MAIN
#define CHECK(ok, ...) do { printf(__VA_ARGS__); printf("%s\n", (ok) ? "" : ": FAIL"); if (!(ok)) exit(1); } while (0)

static NSString *capture_stderr(void (^block)(void)) {
    int p[2];
    if (pipe(p) != 0) return @"";
    fflush(stderr);
    int saved = dup(STDERR_FILENO);
    dup2(p[1], STDERR_FILENO);
    close(p[1]);
    block();
    fflush(stderr);
    dup2(saved, STDERR_FILENO);
    close(saved);
    NSMutableData *data = [NSMutableData data];
    char buf[1024];
    ssize_t n;
    while ((n = read(p[0], buf, sizeof buf)) > 0) [data appendBytes:buf length:(NSUInteger)n];
    close(p[0]);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

static void expect(NSString *want, const char *what) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:20];
    // The presses go out 30 ms apart; then a little longer, for one too many.
    while (![box isEqualToString:want] && end.timeIntervalSinceNow > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
    CHECK([box isEqualToString:want], "%s: the box holds \"%s\"", what, box.UTF8String);
}

static void check_real_open(BOOL login, const char *label) {
    if (login) {
        sp_kb_button_update();
        CHECK(sp_kb_button && !sp_kb_button.hidden, "%s: the Keyboard button shows", label);
        [sp_kb_button sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
    } else {
        sp_keyboard_focus(YES, CGRectMake(0.1, 0.1, 0.4, 0.05), 1);
    }
    SPKeyboardView *v = sp_kb_view;
    CHECK(v.superview == sp_window.rootViewController.view, "%s: the keyboard's view is in the game's", label);
    CHECK([v respondsToSelector:@selector(autocapitalizationType)] &&
              v.autocapitalizationType == UITextAutocapitalizationTypeNone, "no automatic capitals");
    // Autocorrect and the keyboard's kind stay the system's defaults, which a view gets by not saying.
    CHECK(![v respondsToSelector:@selector(autocorrectionType)] && ![v respondsToSelector:@selector(spellCheckingType)] &&
              ![v respondsToSelector:@selector(keyboardType)], "autocorrect and the keyboard's kind left alone");
    // Case is the keyboard's say: what it inserts reaches the box as it is, after a period too.
    for (NSString *s in @[@"H", @"i", @".", @" ", @"t", @"e", @"h"]) [v insertText:s];
    expect(@"Hi. teh", "typing");
    // As autocorrect does it: the word replaced in place.
    [v replaceRange:[v textRangeFromPosition:[v positionFromPosition:v.endOfDocument offset:-3] toPosition:v.endOfDocument]
           withText:@"the"];
    expect(@"Hi. the", "autocorrect");
    [v deleteBackward];
    expect(@"Hi. th", "Delete");
    // Emptied (Return, or a touch on the game): Delete still reaches what the box held before.
    [v sp_forget];
    CHECK(v.autocapitalizationType == UITextAutocapitalizationTypeNone, "none once the buffer's emptied");
    [v deleteBackward];
    expect(@"Hi. t", "Delete past the buffer's start");
    [v insertText:@"GG"];
    expect(@"Hi. tGG", "capitals typed");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        const char *mode = argv[1];
        box = [NSMutableString string];
        sp_window = [SPTestWindow new];
        sp_window.rootViewController = [UIViewController new];
        SPInputView *host = [[SPInputView alloc] initWithFrame:CGRectMake(0, 0, 800, 400)];
        sp_window.rootViewController.view = host;

        if (!strcmp(mode, "login") || !strcmp(mode, "chat")) {
            check_real_open(!strcmp(mode, "login"), mode);
            return 0;
        }
        if (!strcmp(mode, "warm-once")) {
            NSString *log1 = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 1, "warm-once: warm view added once (%d)", warmViewsAdded);
            CHECK(lastWarmView && lastWarmView.superview == nil, "warm-once: warm view removed");
            CHECK(hostBecomeFRCount == 1, "warm-once: host restored as first responder (%d)", hostBecomeFRCount);
            CHECK([log1 containsString:@"keyboard: warmed in "], "warm-once: logged timing line");
            CHECK(![log1 containsString:@"shown"] && ![log1 containsString:@"closed"], "warm-once: no shown/closed log");
            CHECK(sp_kb_view == nil && !sp_keyboard_up(), "warm-once: SPKeyboardView untouched");
            CHECK(postedEvents == 0 && box.length == 0, "warm-once: no key or text event posted");
            CHECK(hoverOpenCalls == 0 && hudZoomedTrueCalls == 0, "warm-once: no hover open or zoom");
            CHECK(CGAffineTransformIsIdentity(host.transform), "warm-once: host transform unchanged");
            // Traits on SPKeyboardWarmView match SPKeyboardView.
            id<UITextInputTraits> t = (id<UITextInputTraits>)lastWarmView;
            CHECK(t.keyboardAppearance == UIKeyboardAppearanceDark &&
                  t.autocapitalizationType == UITextAutocapitalizationTypeNone &&
                  t.smartQuotesType == UITextSmartQuotesTypeNo &&
                  t.smartDashesType == UITextSmartDashesTypeNo &&
                  t.inlinePredictionType == UITextInlinePredictionTypeNo &&
                  t.writingToolsBehavior == UIWritingToolsBehaviorNone,
                  "warm-once: traits match SPKeyboardView");
            // Second call is a no-op.
            NSString *log2 = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 1, "warm-once: second call did not warm again (%d)", warmViewsAdded);
            CHECK(log2.length == 0, "warm-once: second call logged nothing");
            // First real opening still works identically afterwards.
            check_real_open(NO, "warm-then-chat");
            return 0;
        }
        if (!strcmp(mode, "warm-off")) {
            setenv("SP_KEYBOARD_WARM", "0", 1);
            NSString *log = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 0 && log.length == 0, "warm-off: skipped when SP_KEYBOARD_WARM=0");
            return 0;
        }
        if (!strcmp(mode, "warm-hwkb")) {
            fakeCoalescedKeyboard = [NSObject new];
            NSString *log = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 0 && log.length == 0, "warm-hwkb: skipped with hardware keyboard");
            return 0;
        }
        if (!strcmp(mode, "warm-mem")) {
            fakeMemoryPressure = YES;
            NSString *log = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 0 && log.length == 0, "warm-mem: skipped under memory pressure");
            return 0;
        }
        if (!strcmp(mode, "warm-inactive")) {
            fakeAppActive = NO;
            NSString *log = capture_stderr(^{ sp_keyboard_warm(); });
            CHECK(warmViewsAdded == 0 && log.length == 0, "warm-inactive: skipped when app is inactive");
            return 0;
        }
        return 2;
    }
}
#endif
