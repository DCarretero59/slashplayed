// The on-screen keyboard (iPhone and iPad): the system keyboard, typing into the game as key presses, the
// way a hardware keyboard's do. #included at the end of the generated libspAppKit.m (gen_stubs.py
// EXTRA_INCLUDES), after spevent.m, whose event queue it posts to and whose input view hosts it, and
// sphover.m, which reads the SPKeyboard addon's strip.
//
// When it comes up: in game, when one of the game's text boxes gains focus (the SPKeyboard addon says
// which and where, addon/SPKeyboard; tapping chat's Say, or Return), and it closes when the box loses
// focus (Return sent the line, Escape), so letters never go to the game's key bindings unasked. The touch
// edit menu's Keyboard (spevent.m) brings it up for the focused box, presses Return to open chat when no
// box has focus, and on the login and character screens, where addons don't run, brings it up for the
// spot the menu was opened at; there only the bar's Done closes it. Done closes it anywhere. Until the game
// is first entered, a Keyboard button in the corner does what the menu's does there (an authenticator's code).
//
// The keyboard belongs to a hidden view of its own (SPKeyboardView), not the input view: a view that takes
// text and is first responder brings the keyboard up whenever there's no hardware keyboard, and the input
// view is first responder for the whole game. The hidden view is first responder only while the keyboard
// is up.
//
// It's a full UITextInput over a hidden buffer, not the bare UIKeyInput a key-per-letter keyboard needs:
// the keyboard's dictation key (the mic) is only offered to a full text input. The app never asks for the
// microphone itself (no NSMicrophoneUsageDescription, no SFSpeechRecognizer), so an audio-input request
// from the game still fails closed. The buffer holds what was typed since the keyboard came up, the last
// Return, or the last touch on the game; after each change the game gets Backspaces back to where the
// buffer and what it was sent first differ, then the new text as key presses. So whatever the keyboard
// does to the buffer (a key, autocorrect replacing a word, dictation revising a phrase, the space bar's
// trackpad moving the caret) ends with the game's box holding the same text, as long as its caret was at
// the end, which a touch keyboard can't move. Composing languages (Japanese, Chinese, Korean) keep their
// marked text in the buffer and reach the game when it's committed; drawing it as it's composed would
// need the game view's own setMarkedText:.
//
// On an iPhone the keyboard covers most of the game, so while it's up the game is magnified onto the box
// (or the menu's spot) and placed above the keyboard. The zoom is the input view's own transform, so UIKit
// maps touches through it: a touch lands where the game under it is drawn. An iPad's keyboard can float or
// split, so it gets no zoom.
//
// Nothing here logs what's typed, pasted, or dictated, or how much: chat, the authenticator code, and a
// password can all go through it. The key presses go to the queue unlogged (sp_post_quiet), and the log
// says only that the keyboard came up or closed, that Done or Paste was tapped (or Paste stopped because
// focus changed during the prompt), where the focused box is and the zoom went, and that dictation
// started or ended. The buffer is emptied at every Return, Paste, and Done, and when the game is touched.

#if !TARGET_OS_VISION
#include <time.h>
#define SP_KB_LINKAGE static
#include "spkeyboardpaste.m"

static void sp_keyboard_say(NSString *s) {
    static int logged;
    if (logged++ >= 200) return;
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] keyboard: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] keyboard: %s\n", s.UTF8String);
}

// ---- typing: characters to key presses
//
// The presses go out one at a time, each key up 30 ms after its down and the next key's down with it, as
// a fast typist's would: a down and its up in the same pump could reach a game that reads key state once
// a frame as nothing (sptouchpad.m), and keys that overlap could read as a key held. A dictated phrase is
// typed at about 33 characters a second.
//
// The queue, revocable sync diffing, US key-code mapping, and clipboard paste sanitization live in
// spkeyboardpaste.h/.m (SPKeyboardQueue) so apps/companion/Tests exercises the exact same production
// code on the Mac. Every posted SPEvent is created fresh at delivery time and never mutated afterwards.
static void sp_kb_button_update(void);     // the Keyboard button (below): shown or not
static BOOL sp_kb_focus_allows_paste(void);
static void sp_kb_note_return(void);
static void sp_keyboard_cancel_without_flushing(void);

static SPKeyboardQueue *sp_kb_queue(void) {
    static SPKeyboardQueue *q;
    if (!q) {
        q = [[SPKeyboardQueue alloc] initWithPostEvent:^(BOOL isDown, unsigned short mac, NSString *chars, uint64_t pasteSeq) {
            SPEvent *e = sp_event(isDown ? SPKeyDown : SPKeyUp);
            e->modifierFlags &= ~(NSUInteger)(SPShift | SPControl | SPOption | SPCommand);
            e->keyCode = mac;
            e->characters = e->charactersIgnoringModifiers = chars;
            e->pasteSeq = pasteSeq;
            if (sp_function_char(mac) >= 0xF700) e->modifierFlags |= SPFunction;
            sp_post_quiet(e);
        } dropUnreadPaste:^BOOL(uint64_t downPasteSeq, BOOL *outDroppedAny) {
            return sp_kb_drop_unread_paste_events(sp_events, downPasteSeq,
                                                  ^uint64_t(id ev) { return ((SPEvent *)ev)->pasteSeq; },
                                                  ^BOOL(id ev) { return ((SPEvent *)ev)->type == SPKeyDown; },
                                                  outDroppedAny);
        } hasUnreadPaste:^BOOL {
            return sp_kb_has_unread_paste_down(sp_events,
                                               ^uint64_t(id ev) { return ((SPEvent *)ev)->pasteSeq; },
                                               ^BOOL(id ev) { return ((SPEvent *)ev)->type == SPKeyDown; });
        } hasUnreadReturn:^BOOL {
            return sp_kb_has_unread_return_event(sp_events,
                                                 ^unsigned short(id ev) { return ((SPEvent *)ev)->keyCode; },
                                                 ^BOOL(id ev) {
                                                     NSUInteger t = ((SPEvent *)ev)->type;
                                                     return t == SPKeyDown || t == SPKeyUp;
                                                 });
        } scheduleTick:^(NSUInteger tickGen) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                SPKeyboardQueue *queue = sp_kb_queue();
                if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground &&
                    (queue.hasPendingPaste || queue.hasKeyDown)) {
                    sp_keyboard_cancel_without_flushing();
                }
                [queue tickIfGeneration:tickGen];
            });
        }];
    }
    return q;
}

static void sp_kb_backspace(BOOL synced) {
    [sp_kb_queue() pressBackspaceSynced:synced];
}

static void sp_kb_return(void) {
    sp_kb_note_return();
    [sp_kb_queue() pressReturn];
}

// ---- the iPhone's zoom

static SPInputView *sp_kb_host;
static CGRect sp_kb_target;        // what's typed in: the focused box, or (no size) the menu's point;
                                   // UIKit, in the host (untransformed)
static CGRect sp_kb_frame;         // the keyboard's last frame, in the host's window; empty when hidden
static BOOL sp_kb_rotating;

static CGFloat sp_kb_zoom_scale(void) {
    static CGFloat s;
    if (!s) s = getenv("SP_KEYBOARD_ZOOM") ? atof(getenv("SP_KEYBOARD_ZOOM")) : 2;
    return s < 1 ? 1 : s;
}

static BOOL sp_kb_zooms(void) {
    return UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone && sp_kb_zoom_scale() > 1;
}

// Scale s about the target's center P, as much as SP_KEYBOARD_ZOOM (2) but no more than fits the box's
// width across. P lands across where it was if it can; down, a box's bottom lands just above the
// keyboard, so the chat lines over the box stay in view, and the menu's point 60% down the space above
// it. Each is clamped so the magnified game still fills the window from the left edge to the right and
// from the top to the keyboard: no edge of it shows (a box at the very bottom sits on the keyboard).
static CGAffineTransform sp_kb_zoom_transform(void) {
    UIView *v = sp_kb_host;
    CGSize b = v.bounds.size;
    CGFloat above = CGRectIsEmpty(sp_kb_frame) ? b.height : MIN(b.height, CGRectGetMinY(sp_kb_frame));
    if (!sp_kb_zooms() || above >= b.height || above <= 0 || b.width <= 0) return CGAffineTransformIdentity;
    CGRect r = sp_kb_target;
    CGFloat s = MAX(1, MIN(sp_kb_zoom_scale(), b.width * 0.95 / MAX(r.size.width, 1)));
    CGFloat px = CGRectGetMidX(r), py = CGRectGetMidY(r);
    CGFloat want_y = r.size.height ? above - 6 - s * r.size.height / 2 : above * 0.6;
    CGFloat to_x = MAX(b.width - s * (b.width - px), MIN(s * px, b.width / 2));
    CGFloat to_y = MAX(above - s * (b.height - py), MIN(s * py, want_y));
    // A view's transform is about its center.
    CGFloat cx = b.width / 2, cy = b.height / 2;
    return CGAffineTransformMake(s, 0, 0, s, to_x - cx - s * (px - cx), to_y - cy - s * (py - cy));
}

static NSUInteger sp_kb_zoom_anim_gen;
static BOOL sp_kb_zoom_animating;

static void sp_kb_apply_zoom(NSDictionary *info) {
    if (!sp_kb_host || sp_kb_rotating) return;
    CGAffineTransform t = sp_kb_zoom_transform();
    BOOL zoomed = !CGAffineTransformIsIdentity(t);
    if (zoomed) sp_hud_set_keyboard_zoomed(YES);
    if (CGAffineTransformEqualToTransform(t, sp_kb_host.transform)) {
        // UIView animations commit the model transform immediately; wait for an in-flight unzoom
        // animation to finish so back-to-back WillChangeFrame + WillHide notifications don't reveal
        // the HUD while the presentation layer is still scaled.
        if (!zoomed && !sp_kb_zoom_animating) sp_hud_set_keyboard_zoomed(NO);
        return;
    }
    if (zoomed)
        sp_keyboard_say([NSString stringWithFormat:@"zoomed %.2gx onto %.0f,%.0f %.0fx%.0f, the keyboard's top at %.0f", t.a,
                         sp_kb_target.origin.x, sp_kb_target.origin.y, sp_kb_target.size.width,
                         sp_kb_target.size.height, CGRectGetMinY(sp_kb_frame)]);
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions curve = [info[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue] << 16;
    NSUInteger gen = ++sp_kb_zoom_anim_gen;
    sp_kb_zoom_animating = YES;
    [UIView animateWithDuration:duration delay:0
                        options:curve | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ sp_kb_host.transform = t; }
                     completion:^(BOOL finished) {
                         if (sp_kb_zoom_anim_gen != gen) return;
                         sp_kb_zoom_animating = NO;
                         if (!zoomed && sp_kb_host && CGAffineTransformIsIdentity(sp_kb_host.transform))
                             sp_hud_set_keyboard_zoomed(NO);
                     }];
}

// The window sets its root view's frame as it turns, which a transform would throw off: the zoom comes off
// for the turn and goes back on after (SPRootViewController).
static void sp_keyboard_rotation(BOOL starting) {
    if (!sp_kb_host) return;
    sp_kb_rotating = starting;
    if (starting) {
        sp_kb_zoom_anim_gen++;
        sp_kb_zoom_animating = NO;
        sp_kb_host.transform = CGAffineTransformIdentity;
    } else {
        sp_kb_apply_zoom(nil);
    }
}

// ---- the hidden text input

@interface SPTextPosition : UITextPosition
@property (nonatomic) NSUInteger offset;
@property (nonatomic) BOOL start;  // beginningOfDocument's: see comparePosition:
@end
@implementation SPTextPosition
@end

@interface SPTextRange : UITextRange
@property (nonatomic) NSRange range;
@end
@implementation SPTextRange
- (UITextPosition *)start {
    SPTextPosition *p = [[SPTextPosition alloc] init];
    p.offset = self.range.location;
    return p;
}
- (UITextPosition *)end {
    SPTextPosition *p = [[SPTextPosition alloc] init];
    p.offset = NSMaxRange(self.range);
    return p;
}
- (BOOL)isEmpty {
    return self.range.length == 0;
}
@end

static SPTextRange *sp_kb_range(NSRange r) {
    SPTextRange *t = [[SPTextRange alloc] init];
    t.range = r;
    return t;
}

@interface SPKeyboardView : UIView <UITextInput>
@end

static SPKeyboardView *sp_kb_view;

@implementation SPKeyboardView {
    NSMutableString *_text;  // the buffer
    NSRange _sel;
    NSRange _marked;         // location NSNotFound when there's none
    BOOL _syncQueued;        // a sp_sync is coming this run-loop turn
    BOOL _closingWithDone;   // explicit Done tap (vs involuntary resignation)
    UIView *_bar;
    UITextInputStringTokenizer *_tokenizer;
}
@synthesize inputDelegate, markedTextStyle;

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _text = [NSMutableString string];
    _marked = NSMakeRange(NSNotFound, 0);
    [self sp_make_bar];
    [NSNotificationCenter.defaultCenter addObserverForName:UITextInputCurrentInputModeDidChangeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        if (!self.isFirstResponder) return;
        static BOOL dictating;
        BOOL now = [self.textInputMode.primaryLanguage isEqualToString:@"dictation"];
        if (now != dictating) sp_keyboard_say(now ? @"dictation started" : @"dictation ended");
        dictating = now;
    }];
    return self;
}

// Touches pass through to the game: this view is only a first responder.
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

// No three-finger editing gestures here either: a three-finger press is the middle button.
- (UIEditingInteractionConfiguration)editingInteractionConfiguration {
    return UIEditingInteractionConfigurationNone;
}

- (UIView *)inputAccessoryView {
    return _bar;
}

// The bar over the keyboard: Paste beside Done. Plain UIButtons on a plain view, not a toolbar's bar
// buttons: pressing a Liquid Glass bar button (its flex interaction) switches UIKit's touch delivery to
// the frame-paced update cycle (UpdateCycle's driver, the scheduler's "waiting main inputs" step), and
// under the shared main thread (spuikit.m) that step waits out a backup timer, ~20 s on iOS 27.2.1,
// before it dispatches anything: the press's lift and every touch after it, app-wide. A plain UIButton's
// touches take the ordinary path (iPhone 16 Pro: each Done in under 30 ms). UIPasteControl was not used
// here so Paste matches Done's plain control and feeds the key queue directly only on an explicit tap
// (never passively polling UIPasteboard in the background).
- (void)sp_make_bar {
    _bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    _bar.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _bar.backgroundColor = UIColor.secondarySystemBackgroundColor;

    UIButtonConfiguration *pc = [UIButtonConfiguration plainButtonConfiguration];
    pc.title = @"Paste";
    pc.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = [a mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
        return m;
    };
    UIButton *paste = [UIButton buttonWithConfiguration:pc primaryAction:nil];
    [paste addTarget:self action:@selector(sp_paste) forControlEvents:UIControlEventPrimaryActionTriggered];
    paste.translatesAutoresizingMaskIntoConstraints = NO;

    UIButtonConfiguration *dc = [UIButtonConfiguration plainButtonConfiguration];
    dc.title = @"Done";
    dc.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
        NSMutableDictionary *m = [a mutableCopy];
        m[NSFontAttributeName] = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        return m;
    };
    UIButton *done = [UIButton buttonWithConfiguration:dc primaryAction:nil];
    [done addTarget:self action:@selector(sp_done) forControlEvents:UIControlEventPrimaryActionTriggered];
    done.translatesAutoresizingMaskIntoConstraints = NO;

    [_bar addSubview:paste];
    [_bar addSubview:done];
    NSLayoutConstraint *pasteLeading =
        [paste.leadingAnchor constraintGreaterThanOrEqualToAnchor:_bar.layoutMarginsGuide.leadingAnchor];
    pasteLeading.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [done.trailingAnchor constraintEqualToAnchor:_bar.layoutMarginsGuide.trailingAnchor],
        [done.centerYAnchor constraintEqualToAnchor:_bar.centerYAnchor],
        [done.heightAnchor constraintEqualToAnchor:_bar.heightAnchor],
        [paste.trailingAnchor constraintEqualToAnchor:done.leadingAnchor constant:-8],
        pasteLeading,
        [paste.centerYAnchor constraintEqualToAnchor:_bar.centerYAnchor],
        [paste.heightAnchor constraintEqualToAnchor:_bar.heightAnchor],
    ]];
}

// Explicit user-initiated paste: reads UIPasteboard only here, sanitizes and caps it, commits any active
// composition and resets the UITextInput buffer so autocorrect never reads pasted text and subsequent
// Backspace or typing stays synchronized, queues unlogged paste presses (cancelled if focus or target
// changes), and best-effort zeroes transient stack buffers. Logs only fixed content-free messages.
- (void)sp_paste {
    [sp_kb_queue() pasteWithIsActive:^BOOL {
        return self.isFirstResponder &&
               UIApplication.sharedApplication.applicationState != UIApplicationStateBackground &&
               sp_kb_focus_allows_paste();
    } readClipboard:^NSString *{
        UIPasteboard *pb = UIPasteboard.generalPasteboard;
        NSString *kept = sp_clipboard_kept_if_unchanged(pb.changeCount);
        if (kept) return kept;
        return pb.hasStrings ? pb.string : nil;
    } beforeDispatch:^{
        [self unmarkText];
        [self sp_forget];
    } log:^(NSString *msg) {
        sp_keyboard_say(msg);
    }];
}

- (void)sp_done {
    sp_keyboard_say(@"Done");
    _closingWithDone = YES;
    [self resignFirstResponder];
    _closingWithDone = NO;
}

- (BOOL)resignFirstResponder {
    if (![super resignFirstResponder]) return NO;
    sp_hover_set_keyboard_open(NO);
    sp_keyboard_say(@"closed");
    // Only an explicit Done tap lets an already-queued short paste finish draining into the still-focused
    // box (such as an authenticator code on the login screen); involuntary resignation discards unflushed
    // and revocable pending typing and cancels remaining unsent paste presses.
    if (_closingWithDone) {
        [sp_kb_queue() bumpTargetGen];
        [self sp_forget];
    } else {
        [self sp_forget_flushing:NO];
        [sp_kb_queue() targetChanged];
    }
    // Hardware keys need the input view to be first responder again, unless a launcher screen took over
    // (it hands the input view back itself when it's done).
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sp_window.rootViewController.presentedViewController && !self.isFirstResponder)
            [sp_kb_host becomeFirstResponder];
        sp_kb_button_update();
    });
    return YES;
}

// Empties the buffer, telling the keyboard (its autocorrect reads the text before the caret):
// the game's box has changed under it, or what was typed is done with.
- (void)sp_forget_flushing:(BOOL)flush {
    if (flush) {
        [self sp_flush];  // what was typed before reaches the game first
        [sp_kb_queue() forgetSent];
    } else {
        _syncQueued = NO;
        [sp_kb_queue() discardSent];
    }
    if (!_text.length && _marked.location == NSNotFound) return;
    [self.inputDelegate selectionWillChange:self];
    [self.inputDelegate textWillChange:self];
    [_text setString:@""];
    _sel = NSMakeRange(0, 0);
    _marked = NSMakeRange(NSNotFound, 0);
    [self.inputDelegate textDidChange:self];
    [self.inputDelegate selectionDidChange:self];
}

- (void)sp_forget {
    [self sp_forget_flushing:YES];
}

// The buffer less the text still being composed.
- (NSString *)sp_committed {
    if (_marked.location == NSNotFound) return [_text copy];
    NSMutableString *s = [_text mutableCopy];
    [s deleteCharactersInRange:_marked];
    return s;
}

// Brings the game's box to the buffer: the last sync's presses still waiting taken back, then Backspaces
// back to where the buffer and what the game holds first differ (at a character's start in both), then the
// rest typed. A line break is a Return: what's before it is sent, then Return, and the buffer starts again
// with what's after it.
- (void)sp_sync {
    _syncQueued = NO;
    NSString *now = [self sp_committed];
    NSRange nl = [now rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet];
    NSString *line = nl.location == NSNotFound ? now : [now substringToIndex:nl.location];
    [sp_kb_queue() syncLine:line];
    if (nl.location == NSNotFound) return;
    sp_kb_return();
    NSString *rest = [now substringFromIndex:NSMaxRange(nl)];
    [self sp_forget];
    if (!rest.length) return;
    [self.inputDelegate textWillChange:self];
    [_text setString:rest];
    _sel = NSMakeRange(rest.length, 0);
    [self.inputDelegate textDidChange:self];
    [self sp_sync];
}

// One sync for every edit in this run-loop turn: UIKit makes a revision as several calls (a delete, then
// the insert), and each synced alone would send Backspaces for text the next one puts back.
- (void)sp_sync_soon {
    if (_syncQueued) return;
    _syncQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_syncQueued) [self sp_sync];
    });
}

// The sync now, if one is coming: before a press that has to follow what was typed.
- (void)sp_flush {
    if (_syncQueued) [self sp_sync];
}

static NSRange sp_kb_clamp(NSRange r, NSUInteger len) {
    NSUInteger loc = MIN(r.location, len);
    return NSMakeRange(loc, MIN(r.length, len - loc));
}

// Every edit is this: r replaced by s, the caret after it, the composition dropped if it's touched or
// moved along if it's after.
- (void)sp_replace:(NSRange)r with:(NSString *)s {
    r = sp_kb_clamp(r, _text.length);
    [_text replaceCharactersInRange:r withString:s];
    if (_marked.location != NSNotFound) {
        if (NSMaxRange(r) < _marked.location) _marked.location = _marked.location + s.length - r.length;
        else if (r.location <= NSMaxRange(_marked)) _marked = NSMakeRange(NSNotFound, 0);
    }
    _sel = NSMakeRange(r.location + s.length, 0);
}

// ---- UIKeyInput

// Yes even when the buffer is empty: the game's box may hold text from before it (a paste, the box's
// last line), and Backspace should reach it.
- (BOOL)hasText {
    return YES;
}

- (void)insertText:(NSString *)text {
    NSRange r = _marked.location != NSNotFound ? _marked : _sel;
    _marked = NSMakeRange(NSNotFound, 0);
    [self sp_replace:r with:text];
    [self sp_sync_soon];
}

- (void)deleteBackward {
    NSRange r = _sel;
    if (!r.length) {
        if (!r.location) {
            [self sp_flush];
            sp_kb_backspace(NO);  // past the buffer's start: the game's own text
            return;
        }
        r = [_text rangeOfComposedCharacterSequenceAtIndex:r.location - 1];
    }
    if (_marked.location != NSNotFound && NSLocationInRange(r.location, _marked)) {
        // Inside the composition: only it shrinks, and nothing goes to the game.
        [_text deleteCharactersInRange:r];
        _marked.length -= MIN(_marked.length, r.length);
        if (!_marked.length) _marked = NSMakeRange(NSNotFound, 0);
        _sel = NSMakeRange(r.location, 0);
        return;
    }
    [self sp_replace:r with:@""];
    [self sp_sync_soon];
}

// ---- UITextInput

- (NSString *)textInRange:(UITextRange *)range {
    if (![range isKindOfClass:SPTextRange.class]) return nil;
    return [_text substringWithRange:sp_kb_clamp(((SPTextRange *)range).range, _text.length)];
}

- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    if (![range isKindOfClass:SPTextRange.class]) return;
    [self sp_replace:((SPTextRange *)range).range with:text];
    [self sp_sync_soon];
}

- (UITextRange *)selectedTextRange {
    return sp_kb_range(_sel);
}

- (void)setSelectedTextRange:(UITextRange *)range {
    if ([range isKindOfClass:SPTextRange.class]) _sel = sp_kb_clamp(((SPTextRange *)range).range, _text.length);
}

- (UITextRange *)markedTextRange {
    return _marked.location == NSNotFound ? nil : sp_kb_range(_marked);
}

- (void)setMarkedText:(NSString *)text selectedRange:(NSRange)selected {
    NSRange r = _marked.location != NSNotFound ? _marked : _sel;
    r = sp_kb_clamp(r, _text.length);
    text = text ?: @"";
    [_text replaceCharactersInRange:r withString:text];
    _marked = text.length ? NSMakeRange(r.location, text.length) : NSMakeRange(NSNotFound, 0);
    selected = sp_kb_clamp(selected, text.length);
    _sel = NSMakeRange(r.location + selected.location, selected.length);
    [self sp_sync_soon];  // the committed text didn't change unless the composition replaced some of it
}

- (void)unmarkText {
    if (_marked.location == NSNotFound) return;
    _sel = NSMakeRange(NSMaxRange(_marked), 0);
    _marked = NSMakeRange(NSNotFound, 0);
    [self sp_sync_soon];
}

- (UITextPosition *)beginningOfDocument {
    SPTextPosition *p = [[SPTextPosition alloc] init];
    p.offset = 0;
    p.start = YES;
    return p;
}

- (UITextPosition *)endOfDocument {
    SPTextPosition *p = [[SPTextPosition alloc] init];
    p.offset = _text.length;
    return p;
}

- (UITextRange *)textRangeFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)to {
    if (![from isKindOfClass:SPTextPosition.class] || ![to isKindOfClass:SPTextPosition.class]) return nil;
    NSUInteger a = ((SPTextPosition *)from).offset, b = ((SPTextPosition *)to).offset;
    return sp_kb_range(NSMakeRange(MIN(a, b), (a > b ? a - b : b - a)));
}

- (UITextPosition *)positionFromPosition:(UITextPosition *)position offset:(NSInteger)offset {
    if (![position isKindOfClass:SPTextPosition.class]) return nil;
    NSInteger o = (NSInteger)((SPTextPosition *)position).offset + offset;
    if (o < 0 || o > (NSInteger)_text.length) return nil;
    SPTextPosition *p = [[SPTextPosition alloc] init];
    p.offset = o;
    return p;
}

// One line: up and down go nowhere.
- (UITextPosition *)positionFromPosition:(UITextPosition *)position inDirection:(UITextLayoutDirection)direction
                                  offset:(NSInteger)offset {
    if (direction == UITextLayoutDirectionLeft) return [self positionFromPosition:position offset:-offset];
    if (direction == UITextLayoutDirectionRight) return [self positionFromPosition:position offset:offset];
    return position;
}

// The document's beginning comes before the buffer's offset 0: the game's box may hold text before the
// buffer (the buffer starts empty at every Return and touch), so the caret is never at the start. A held
// Delete's repeat stops once the caret compares the same as beginningOfDocument (UIKit's
// _selectionAtDocumentStart, iOS 26.5's), which at offset 0 left a held Delete one Backspace.
- (NSComparisonResult)comparePosition:(UITextPosition *)position toPosition:(UITextPosition *)other {
    BOOL s = ((SPTextPosition *)position).start, t = ((SPTextPosition *)other).start;
    if (s != t) return s ? NSOrderedAscending : NSOrderedDescending;
    NSUInteger a = ((SPTextPosition *)position).offset, b = ((SPTextPosition *)other).offset;
    return a < b ? NSOrderedAscending : a > b ? NSOrderedDescending : NSOrderedSame;
}

- (NSInteger)offsetFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)to {
    return (NSInteger)((SPTextPosition *)to).offset - (NSInteger)((SPTextPosition *)from).offset;
}

- (id<UITextInputTokenizer>)tokenizer {
    if (!_tokenizer) _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
    return _tokenizer;
}

- (UITextPosition *)positionWithinRange:(UITextRange *)range farthestInDirection:(UITextLayoutDirection)direction {
    return direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp ? range.start : range.end;
}

- (UITextRange *)characterRangeByExtendingPosition:(UITextPosition *)position
                                       inDirection:(UITextLayoutDirection)direction {
    NSUInteger o = MIN(((SPTextPosition *)position).offset, _text.length);
    return direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp
               ? sp_kb_range(NSMakeRange(0, o)) : sp_kb_range(NSMakeRange(o, _text.length - o));
}

- (NSWritingDirection)baseWritingDirectionForPosition:(UITextPosition *)position
                                          inDirection:(UITextStorageDirection)direction {
    return NSWritingDirectionNatural;
}

- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(UITextRange *)range {
}

// The text isn't drawn here: every rect is this view's, at the menu's point, so what the system draws by
// the caret (dictation's indicator, a composing candidate list) shows by the box being typed in.
- (CGRect)firstRectForRange:(UITextRange *)range {
    return self.bounds;
}

- (CGRect)caretRectForPosition:(UITextPosition *)position {
    return self.bounds;
}

- (NSArray<UITextSelectionRect *> *)selectionRectsForRange:(UITextRange *)range {
    return @[];
}

- (UITextPosition *)closestPositionToPoint:(CGPoint)point {
    return self.endOfDocument;
}

- (UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(UITextRange *)range {
    return range.end;
}

- (UITextRange *)characterRangeAtPoint:(CGPoint)point {
    return sp_kb_range(NSMakeRange(_text.length, 0));
}

- (UIView *)textInputView {
    return self;
}

- (void)dictationRecordingDidEnd {
    sp_keyboard_say(@"dictation recording ended");
}

- (void)dictationRecognitionFailed {
    sp_keyboard_say(@"dictation recognition failed");
}

// ---- UITextInputTraits
//
// The game's dark, with the keyboard's own help (autocorrect, predictions) as in any text field, but no
// curly quotes or long dashes, which game chat doesn't use and which no US key types. No inline
// predictions or Writing Tools: they draw over text this view doesn't draw. No automatic capitals, which a
// view that doesn't say gets: each Shift the keyboard turns on or off by itself (as it opens, after the first
// letter, as the buffer empties) lays out its keys again on the main thread, which the game's frames share.
- (UIKeyboardAppearance)keyboardAppearance {
    return UIKeyboardAppearanceDark;
}
- (UITextAutocapitalizationType)autocapitalizationType {
    return UITextAutocapitalizationTypeNone;
}
- (UITextSmartQuotesType)smartQuotesType {
    return UITextSmartQuotesTypeNo;
}
- (UITextSmartDashesType)smartDashesType {
    return UITextSmartDashesTypeNo;
}
- (UITextInlinePredictionType)inlinePredictionType {
    return UITextInlinePredictionTypeNo;
}
- (UIWritingToolsBehavior)writingToolsBehavior {
    return UIWritingToolsBehaviorNone;
}
@end

// ---- prewarming UIKit and TextInputUI's keyboard subsystem

// Lightweight throwaway UITextInput used once while the loading screen is up to warm UIKit and
// TextInputUI's keyboard layout, font, and input-manager caches before the client's first frames.
// Kept separate from SPKeyboardView so warming never touches SPKeyboardQueue, sp_events, the
// keyboard bar, hover/zoom state, or "shown"/"closed" logs, while declaring identical
// UITextInputTraits so UIKit loads the exact dark, non-auto-capitalizing keyboard.
@interface SPKeyboardWarmView : UIView <UITextInput>
@end

@implementation SPKeyboardWarmView {
    UITextInputStringTokenizer *_tokenizer;
}
@synthesize inputDelegate, markedTextStyle;

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event { return NO; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (UIEditingInteractionConfiguration)editingInteractionConfiguration { return UIEditingInteractionConfigurationNone; }
- (BOOL)hasText { return NO; }
- (void)insertText:(NSString *)text {}
- (void)deleteBackward {}
- (NSString *)textInRange:(UITextRange *)range { return @""; }
- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {}
- (UITextRange *)selectedTextRange { return sp_kb_range(NSMakeRange(0, 0)); }
- (void)setSelectedTextRange:(UITextRange *)range {}
- (UITextRange *)markedTextRange { return nil; }
- (void)setMarkedText:(NSString *)text selectedRange:(NSRange)selectedRange {}
- (void)unmarkText {}
- (UITextPosition *)beginningOfDocument { SPTextPosition *p = [SPTextPosition new]; p.offset = 0; p.start = YES; return p; }
- (UITextPosition *)endOfDocument { SPTextPosition *p = [SPTextPosition new]; p.offset = 0; return p; }
- (UITextRange *)textRangeFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)to { return sp_kb_range(NSMakeRange(0, 0)); }
- (UITextPosition *)positionFromPosition:(UITextPosition *)position offset:(NSInteger)offset { return nil; }
- (UITextPosition *)positionFromPosition:(UITextPosition *)position inDirection:(UITextLayoutDirection)direction
                                  offset:(NSInteger)offset { return position; }
- (NSComparisonResult)comparePosition:(UITextPosition *)position toPosition:(UITextPosition *)other { return NSOrderedSame; }
- (NSInteger)offsetFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)to { return 0; }
- (id<UITextInputTokenizer>)tokenizer {
    if (!_tokenizer) _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
    return _tokenizer;
}
- (UITextPosition *)positionWithinRange:(UITextRange *)range farthestInDirection:(UITextLayoutDirection)direction { return range.end; }
- (UITextRange *)characterRangeByExtendingPosition:(UITextPosition *)position
                                       inDirection:(UITextLayoutDirection)direction { return sp_kb_range(NSMakeRange(0, 0)); }
- (NSWritingDirection)baseWritingDirectionForPosition:(UITextPosition *)position
                                          inDirection:(UITextStorageDirection)direction { return NSWritingDirectionNatural; }
- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(UITextRange *)range {}
- (CGRect)firstRectForRange:(UITextRange *)range { return CGRectZero; }
- (CGRect)caretRectForPosition:(UITextPosition *)position { return CGRectZero; }
- (NSArray<UITextSelectionRect *> *)selectionRectsForRange:(UITextRange *)range { return @[]; }
- (UITextPosition *)closestPositionToPoint:(CGPoint)point { return self.endOfDocument; }
- (UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(UITextRange *)range { return range.end; }
- (UITextRange *)characterRangeAtPoint:(CGPoint)point { return sp_kb_range(NSMakeRange(0, 0)); }
- (UIView *)textInputView { return self; }

// Identical UITextInputTraits to SPKeyboardView so UIKit caches the same dark, non-auto-cap layout.
- (UIKeyboardAppearance)keyboardAppearance { return UIKeyboardAppearanceDark; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextSmartQuotesType)smartQuotesType { return UITextSmartQuotesTypeNo; }
- (UITextSmartDashesType)smartDashesType { return UITextSmartDashesTypeNo; }
- (UITextInlinePredictionType)inlinePredictionType { return UITextInlinePredictionTypeNo; }
- (UIWritingToolsBehavior)writingToolsBehavior { return UIWritingToolsBehaviorNone; }
@end

static BOOL sp_kb_warmed;
static BOOL sp_kb_warming;

#ifndef SP_KB_WARM_APP_ACTIVE
static BOOL sp_kb_warm_app_active(UIView *host) {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return NO;
    UIWindow *w = host.window;
    if (!w || !w.isKeyWindow) return NO;
    if (w.windowScene && w.windowScene.activationState != UISceneActivationStateForegroundActive) return NO;
    if (w.rootViewController.presentedViewController) return NO;
    return YES;
}
#define SP_KB_WARM_APP_ACTIVE(host) sp_kb_warm_app_active(host)
#endif

static BOOL sp_keyboard_up(void);

// Runs once per process after the loading screen is committed and before the client's first frames.
// Synchronous become+resign inside performWithoutAnimation: with Core Animation actions disabled
// loads the keyboard subsystem without ever committing a visible keyboard frame, then immediately
// restores SPInputView as first responder. SP_KEYBOARD_WARM=0 disables it.
static void sp_keyboard_warm(void) {
    if (sp_kb_warmed) return;
    sp_kb_warmed = YES;
    const char *env = getenv("SP_KEYBOARD_WARM");
    if (env && !strcmp(env, "0")) return;
    if (sp_keyboard_up()) return;
    if (GCKeyboard.coalescedKeyboard) return;
    if (sp_memory_under_pressure()) return;
    SPInputView *host = (SPInputView *)sp_window.rootViewController.view;
    if (![host isKindOfClass:SPInputView.class]) return;
    if (!SP_KB_WARM_APP_ACTIVE(host)) return;

    sp_kb_warming = YES;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    __block BOOL became = NO;
    Class transaction = NSClassFromString(@"CATransaction");
    [transaction begin];
    [transaction setDisableActions:YES];
    [UIView performWithoutAnimation:^{
        SPKeyboardWarmView *warm = [[SPKeyboardWarmView alloc] initWithFrame:CGRectZero];
        [host addSubview:warm];
        became = [warm becomeFirstResponder];
        if (became) [warm resignFirstResponder];
        [warm removeFromSuperview];
        if (!sp_window.rootViewController.presentedViewController && !sp_keyboard_up())
            [host becomeFirstResponder];
    }];
    [transaction commit];
    double ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
    sp_kb_warming = NO;
    sp_keyboard_say([NSString stringWithFormat:@"warmed in %.1f ms%s", ms, became ? "" : " (skipped by UIKit)"]);
}

// ---- for spevent.m

static BOOL sp_keyboard_up(void) {
    return sp_kb_view.isFirstResponder;
}

// Clears the hidden UITextInput buffer without flushing (discarding revocable pending typing) before
// cancelling queued paste presses: used on backgrounding and when a launcher screen or hardware
// keyboard preempts focus while SPKeyboardView may still be first responder.
static void sp_keyboard_cancel_without_flushing(void) {
    if (sp_keyboard_up()) [sp_kb_view sp_forget_flushing:NO];
    [sp_kb_queue() targetChanged];
}

// A touch on the game, or the edit menu's Paste: the box being typed in may have changed, or another one
// have focus, so autocorrect mustn't reach back into it and any unsent keyboard-bar paste is cancelled.
static void sp_keyboard_forget(void) {
    if (sp_keyboard_up()) [sp_kb_view sp_forget];
    [sp_kb_queue() targetChanged];
}

// target: the focused box, or (no size) the menu's point; UIKit, in the game's view. Again while it's up,
// for another box: the zoom moves to it, and the buffer starts over.
static void sp_keyboard_open(CGRect target) {
    SPInputView *host = (SPInputView *)sp_window.rootViewController.view;
    if (![host isKindOfClass:SPInputView.class]) return;
    if (!sp_kb_view) {
        sp_kb_view = [[SPKeyboardView alloc] initWithFrame:CGRectZero];
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if (sp_kb_warming || !sp_keyboard_up() || !sp_kb_host.window) return;
            UIWindow *w = sp_kb_host.window;
            CGRect kb = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
            sp_kb_frame = [w convertRect:kb fromCoordinateSpace:w.windowScene.screen.coordinateSpace];
            sp_kb_apply_zoom(n.userInfo);
        }];
        [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if (sp_kb_warming) return;
            sp_kb_frame = CGRectZero;
            sp_kb_apply_zoom(n.userInfo);
        }];
        // A hardware keyboard types for itself, through the input view, so it closes this one.
        [nc addObserverForName:GCKeyboardDidConnectNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            if (sp_keyboard_up()) [sp_kb_view resignFirstResponder];
            else [sp_kb_queue() targetChanged];
        }];
        // Cancel running paste if the app backgrounds. (We deliberately do not cancel on
        // WillResignActive: overlays like Control Center leave the same box focused, and iOS's
        // Allow Paste alert can resign active around a synchronous clipboard read.)
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            sp_keyboard_cancel_without_flushing();
        }];
    }
    sp_kb_host = host;
    sp_kb_target = target;
    // Where the system draws by the caret (dictation's indicator, a composing candidate list).
    sp_kb_view.frame = target.size.width ? target : CGRectInset(target, -1, -10);
    if (sp_kb_view.superview != host) [host addSubview:sp_kb_view];
    if (sp_keyboard_up()) {
        [sp_kb_view sp_forget];
        [sp_kb_queue() targetChanged];
        sp_kb_apply_zoom(nil);
        return;
    }
    [sp_kb_queue() targetChanged];
    sp_keyboard_say(target.size.width ? @"shown for the focused box" : @"shown at the edit menu's point");
    sp_hover_set_keyboard_open(YES);
    [sp_kb_view becomeFirstResponder];
    sp_kb_button_update();
}

// ---- the Keyboard button (the login and character screens)
//
// Before the game's first strip (the login screen, an authenticator's code, the character screens) nothing
// says a box has focus, so a tap on one brings nothing up, and the edit menu's Keyboard is out of sight: a
// tap on the box only left the person stuck at the authenticator prompt (issue #158). So until the strip
// first shows, a Keyboard button sits in the game's top right whenever the keyboard's down (no hardware
// keyboard). It opens the keyboard as the menu's does, at the last spot the game was touched (tap the box,
// then the button), or the game's middle, where the authenticator's box is. Once the strip has shown it's
// gone for good: in game a box's focus brings the keyboard up itself, and a button over cinematics and
// loading screens would only be in the way.

static UIButton *sp_kb_button;
static BOOL sp_kb_strip_seen;
static CGPoint sp_kb_touched = {NAN, NAN};  // UIKit, in the game's view

static void sp_kb_button_update(void) {
    UIView *host = sp_window.rootViewController.view;
    BOOL show = !sp_kb_strip_seen && !sp_keyboard_up() && !GCKeyboard.coalescedKeyboard &&
                [host isKindOfClass:SPInputView.class];
    if (show && !sp_kb_button) {
        UIButtonConfiguration *c = [UIButtonConfiguration grayButtonConfiguration];
        c.image = [UIImage systemImageNamed:@"keyboard"];
        c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        // Not a glass button: the keyboard bar's Done (above) says why.
        sp_kb_button = [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *a) {
            UIView *v = sp_window.rootViewController.view;
            CGPoint at = isnan(sp_kb_touched.x) ? CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds))
                                                : sp_kb_touched;
            sp_keyboard_say(@"the Keyboard button");
            sp_keyboard_open(CGRectMake(at.x, at.y, 0, 0));
        }]];
        sp_kb_button.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        sp_kb_button.accessibilityLabel = @"Keyboard";
        sp_kb_button.translatesAutoresizingMaskIntoConstraints = NO;
        // The game's CAMetalLayer is a bare sublayer of the host's layer (spwindow.m's sp_layer_show), added
        // after this button, and bringSubviewToFront only orders subviews: without this the game covers it.
        // Still under the hover layer (1000) and the loading screen (1500).
        sp_kb_button.layer.zPosition = 1;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[GCKeyboardDidConnectNotification, GCKeyboardDidDisconnectNotification])
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) { sp_kb_button_update(); }];
    }
    if (show && sp_kb_button.superview != host) {
        // Inside the safe area, which is inside the game's rect (the island's strip takes no touches).
        [host addSubview:sp_kb_button];
        [NSLayoutConstraint activateConstraints:@[
            [sp_kb_button.topAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.topAnchor constant:12],
            [sp_kb_button.trailingAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.trailingAnchor constant:-12],
        ]];
    }
    if (show) [host bringSubviewToFront:sp_kb_button];  // over views the game's window added since
    if (sp_kb_button) sp_kb_button.hidden = !show;
    if (sp_kb_strip_seen && sp_kb_button) {
        [sp_kb_button removeFromSuperview];
        sp_kb_button = nil;
    }
    sp_hud_set_kb_button(show ? sp_kb_button : nil);
}

// A touch on the game: where the button's keyboard goes, and the box typed in may have lost focus.
static void sp_keyboard_touched(CGPoint at) {
    sp_hover_note_activity();
    sp_kb_touched = at;
    sp_keyboard_forget();
}

// ---- the focused box (the SPKeyboard addon's strip, sphover.m)

static BOOL sp_kb_focus_known;            // the strip is showing: in game, with the UI on
static BOOL sp_kb_strip_missing;          // true after a missing strip frame while still inside debounce
static int sp_kb_return_settle_frames;    // valid strip frames to wait after Return leaves sp_events
static int sp_kb_focus_calls = -1;        // SPKeyboard.lua's SetFocus counter (0..255), or -1 when unfocused
static CGRect sp_kb_focus = {{INFINITY, INFINITY}, {0, 0}};  // the focused box, UIKit; CGRectNull for none

// Wait a few presented strip frames after Return leaves sp_events when in game, so a Paste tapped in
// the 1-2 frame gap before SPKeyboard reports chat closing cannot land on gameplay bindings (while a
// multi-line box that keeps focus after Return re-enables Paste as soon as those frames pass).
static void sp_kb_note_return(void) {
    sp_hover_note_activity();
    if (sp_kb_focus_known) sp_kb_return_settle_frames = 3;
}

// Per-frame strip presence from sphover.m: pauses in-game paste delivery on the very first missing
// frame (while keeping sphover.m's 30-frame debounce before declaring the strip gone) and resumes on
// the next valid strip frame (after sp_keyboard_focus handles any focus change in that frame).
static void sp_keyboard_strip_frame(BOOL valid) {
    sp_kb_strip_missing = !valid;
    if (!valid) {
        if (sp_kb_focus_known) [sp_kb_queue() setPastePaused:YES];
        return;
    }
    if (sp_kb_return_settle_frames > 0 && ![sp_kb_queue() hasPendingReturn]) sp_kb_return_settle_frames--;
    [sp_kb_queue() setPastePaused:NO];
}

// When the SPKeyboard strip is showing (in game with the UI visible), paste only while a box has
// focus, the strip isn't currently missing, and any recent Return has had a chance to update focus.
// Without a strip (login and character screens, where addons don't run, or a hidden UI, which looks
// the same to sphover.m), manual keyboard mode allows paste whenever the keyboard is up.
static BOOL sp_kb_focus_allows_paste(void) {
    if (!sp_kb_focus_known) return YES;
    return !CGRectIsNull(sp_kb_focus) && !sp_kb_strip_missing && sp_kb_return_settle_frames == 0;
}

// Read-only focus and Return-settle state for spevent.m's edit-menu Paste handoff.
static BOOL sp_keyboard_focus_known(void) {
    return sp_kb_focus_known;
}

static BOOL sp_keyboard_strip_missing(void) {
    return sp_kb_strip_missing;
}

static BOOL sp_keyboard_return_pending(void) {
    return [sp_kb_queue() hasPendingReturn] || sp_kb_return_settle_frames > 0;
}

// The edit menu's Keyboard: the focused box's keyboard; with none focused in game, Return, which opens
// the chat box, and the keyboard follows its focus; outside the game (the login and character screens,
// where addons don't run), the keyboard at the menu's point. at: UIKit, in the game's view.
static void sp_keyboard_menu(CGPoint at) {
    sp_hover_note_activity();
    if (!CGRectIsNull(sp_kb_focus)) {
        sp_keyboard_open(sp_kb_focus);
    } else if (sp_kb_focus_known) {
        sp_keyboard_say(@"Keyboard with no box focused: Return");
        sp_kb_return();
    } else {
        sp_keyboard_open(CGRectMake(at.x, at.y, 0, 0));
    }
}

// From the strip, when it changes: known, whether the strip is showing; box, the focused box in fractions
// of the client's window (origin bottom left), or CGRectNull. A box gaining focus brings the keyboard up
// (not with a hardware keyboard, which types for itself, or under a launcher screen), another box moves
// it there, and the box losing focus (Return sent a chat line, Escape) closes it, so letters don't go to
// the game's key bindings. A keyboard closed with Done stays closed while the box keeps focus, until the
// UI focuses it again (Say chosen with chat open: the addon's message changes, the rect the same).
static void sp_keyboard_focus(BOOL known, CGRect box, int focusCalls) {
    CGRect r = CGRectNull;
    if (!CGRectIsNull(box)) {
        CGRect g = sp_game_rect();
        r = CGRectMake(g.origin.x + box.origin.x * g.size.width, g.origin.y + (1 - box.origin.y - box.size.height) * g.size.height,
                       box.size.width * g.size.width, box.size.height * g.size.height);
    }
    BOOL had = !CGRectIsNull(sp_kb_focus);
    BOOL wasKnown = sp_kb_focus_known;
    BOOL sameBox = had && !CGRectIsNull(r) &&
                   sp_kb_is_same_box_resize(had, sp_kb_focus_calls, focusCalls,
                                            CGRectGetMinX(sp_kb_focus), CGRectGetMinY(sp_kb_focus),
                                            CGRectGetMaxY(sp_kb_focus), CGRectGetWidth(sp_kb_focus),
                                            CGRectGetMinX(r), CGRectGetMinY(r), CGRectGetMaxY(r), CGRectGetWidth(r));
    if (known != sp_kb_focus_known) sp_keyboard_say(known ? @"the SPKeyboard addon's strip is showing" : @"no SPKeyboard strip");
    sp_kb_focus_known = known;
    if (!known || CGRectIsNull(r) || (!sameBox && ![sp_kb_queue() hasPendingReturn])) sp_kb_return_settle_frames = 0;
    if (!known) sp_kb_strip_missing = NO;
    sp_kb_strip_seen |= known;
    sp_kb_button_update();
    sp_kb_focus = r;
    sp_kb_focus_calls = CGRectIsNull(r) ? -1 : focusCalls;
    if (CGRectIsNull(r)) {
        // Close or cancel if a focused box lost focus, if the strip just appeared or disappeared
        // (entering the world, a loading screen, or hidden UI, including cancelling a post-Done
        // draining paste), or if the manual keyboard was left up while known unfocused.
        if (sp_kb_unfocused_should_cancel(had, wasKnown, known, sp_keyboard_up())) {
            if (had || (known && sp_keyboard_up())) sp_keyboard_say(@"no box has focus");
            if (sp_keyboard_up()) [sp_kb_view resignFirstResponder];
            else [sp_kb_queue() targetChanged];
        }
        if (!known) [sp_kb_queue() setPastePaused:NO];
        return;
    }
    if (GCKeyboard.coalescedKeyboard || sp_window.rootViewController.presentedViewController) {
        sp_keyboard_cancel_without_flushing();
        return;
    }
    if (sameBox) {
        // The same edit box resized (e.g. a multi-line chat, macro, or mail box wrapping during a
        // paste): track the new rect and zoom without cancelling the paste or reopening after Done.
        sp_kb_target = r;
        if (sp_keyboard_up()) {
            sp_kb_view.frame = r;
            sp_kb_apply_zoom(nil);
        }
        return;
    }
    // A box's rect, never anything of its text.
    sp_keyboard_say([NSString stringWithFormat:@"a box has focus at %.0f,%.0f %.0fx%.0f", r.origin.x, r.origin.y,
                     r.size.width, r.size.height]);
    sp_keyboard_open(r);
}
#endif
