// The on-screen keyboard's hidden text input, spkeyboard.m itself, on the Mac: built for Mac Catalyst (wait.m
// says how; add -framework CoreGraphics -framework GameController), brought up both ways it is in the game. No keyboard shows and
// no app runs: this checks what the view tells UIKit, and what its edits send the game.
//   ./keyboard <login|chat>       # exits 1 with a line on stdout when the case fails
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <os/log.h>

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
@interface SPInputView : UIView
@end
@implementation SPInputView
- (BOOL)canBecomeFirstResponder { return YES; }
@end
// The Mac running this has a keyboard, which would keep the on-screen one away.
@interface SPNoKeyboard : NSObject
@end
@implementation SPNoKeyboard
+ (id)coalescedKeyboard { return nil; }
@end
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
static SPEvent *sp_event(NSUInteger type) {
    SPEvent *e = [SPEvent new];
    e->type = type;
    return e;
}
static void sp_post_quiet(SPEvent *e) {
    if (e->type != SPKeyDown) return;
    if (e->keyCode != 0x33) [box appendString:e->characters];
    else if (box.length) [box deleteCharactersInRange:NSMakeRange(box.length - 1, 1)];
}
static unichar sp_function_char(unsigned short mac) { return 0; }
static NSString *sp_clipboard_kept_if_unchanged(NSInteger count) { return nil; }
static CGRect sp_game_rect(void) { return sp_window.rootViewController.view.bounds; }
static void sp_hover_note_activity(void) {}
static void sp_hover_set_keyboard_open(BOOL open) {}
static void sp_hud_set_kb_button(UIButton *button) {}
static void sp_hud_set_keyboard_zoomed(BOOL zoomed) {}
#define GCKeyboard SPNoKeyboard
#include "../spkeyboard.m"
#undef GCKeyboard

#ifndef SP_KEYBOARD_TEST_NO_MAIN
#define CHECK(ok, ...) do { printf(__VA_ARGS__); printf("%s\n", (ok) ? "" : ": FAIL"); if (!(ok)) exit(1); } while (0)

static void expect(NSString *want, const char *what) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:20];
    // The presses go out 30 ms apart; then a little longer, for one too many.
    while (![box isEqualToString:want] && end.timeIntervalSinceNow > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.2, false);
    CHECK([box isEqualToString:want], "%s: the box holds \"%s\"", what, box.UTF8String);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL login = argc > 1 && !strcmp(argv[1], "login");
        if (argc != 2 || (!login && strcmp(argv[1], "chat"))) return 2;
        box = [NSMutableString string];
        sp_window = [SPTestWindow new];
        sp_window.rootViewController = [UIViewController new];
        sp_window.rootViewController.view = [[SPInputView alloc] initWithFrame:CGRectMake(0, 0, 800, 400)];
        if (login) {
            sp_kb_button_update();
            CHECK(sp_kb_button && !sp_kb_button.hidden, "login: the Keyboard button shows");
            [sp_kb_button sendActionsForControlEvents:UIControlEventPrimaryActionTriggered];
        } else {
            sp_keyboard_focus(YES, CGRectMake(0.1, 0.1, 0.4, 0.05), 1);
        }
        SPKeyboardView *v = sp_kb_view;
        CHECK(v.superview == sp_window.rootViewController.view, "%s: the keyboard's view is in the game's", argv[1]);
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
    return 0;
}
#endif
