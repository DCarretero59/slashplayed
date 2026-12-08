// Clipboard paste sanitization, US key-code mapping, and key-queue state machine for the on-screen
// keyboard (spkeyboard.m). Foundation and C only, so apps/companion/Tests compiles and runs the
// exact same production code on the Mac.
//
// Privacy: nothing here logs pasted text, character counts, lengths, or clipboard state. Transient
// UTF-16 stack buffers owned by Slashplayed are zeroed with memset_s before returning (best effort:
// immutable NSString copies from UIKit and Foundation are freed unzeroed by ARC).

#ifndef SP_KEYBOARD_PASTE_H
#define SP_KEYBOARD_PASTE_H

#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

// spkeyboard.m defines SP_KB_LINKAGE as static so these C helpers stay internal to libspAppKit.dylib
// and never leak into its exported symbol list or exports.json; SPCompanionTests leaves it external.
#ifndef SP_KB_LINKAGE
#define SP_KB_LINKAGE
#endif

NS_ASSUME_NONNULL_BEGIN

// A key code no Mac keyboard has, so non-US-ASCII characters (é, emoji, CJK) deliver their text
// through NSEvent.characters without tripping a game key binding.
static const unsigned short SP_KB_NO_KEY = 0x6C;
static const unsigned short SP_KB_RETURN_KEY = 0x24;
static const unsigned short SP_KB_BACKSPACE_KEY = 0x33;

// Paste bounds: 256 composed characters (~7.7 s at 30 ms per press) covers authenticator codes and
// WoW's 255-character chat and macro limit; 1024 UTF-16 code units bounds multi-codepoint emoji and
// combining-mark runs; 4096 bounds scanning huge clipboards with leading whitespace or controls;
// 512 caps total pending queue depth across repeated Paste taps.
#define SP_KB_PASTE_MAX_CHARS 256u
#define SP_KB_PASTE_MAX_UNITS 1024u
#define SP_KB_PASTE_MAX_SCAN 4096u
#define SP_KB_PASTE_MAX_QUEUE 512u

typedef NS_ENUM(NSInteger, SPKBPressKind) {
    SPKBPressSynced = 0,  // revocable sp_sync press (typing, dictation, autocorrect)
    SPKBPressKey = 1,     // non-revocable keyboard press (Return, Backspace past buffer start)
    SPKBPressPaste = 2,   // non-revocable pasted press (cancelled if focus or target changes)
};

// AppKit's function-key Private Use Area (NSUpArrowFunctionKey..NSModeSwitchFunctionKey).
static inline BOOL sp_kb_is_function_key_char(unichar c) {
    return c >= 0xF700u && c <= 0xF8FFu;
}

// Best-effort zeroing of transient UTF-16 buffers owned by Slashplayed.
static inline void sp_kb_zero_utf16(unichar *_Nullable buf, size_t count) {
    if (!buf || !count || count > SIZE_MAX / sizeof *buf) return;
    memset_s(buf, count * sizeof *buf, 0, count * sizeof *buf);
}

// Unicode Grapheme_Cluster_Break=Prepend scalars (UAX #29 GB9b). Foundation's
// rangeOfComposedCharacterSequenceAtIndex: does not join Prepend with a following base scalar,
// so sp_kb_paste_dispatch trims trailing Prepend scalars when truncation stops mid-content.
static inline bool sp_kb_is_prepend_cp(uint32_t cp) {
    return (cp >= 0x0600u && cp <= 0x0605u) || cp == 0x06DDu || cp == 0x070Fu ||
           cp == 0x0890u || cp == 0x0891u || cp == 0x08E2u || cp == 0x0D4Eu ||
           cp == 0x110BDu || cp == 0x110CDu || cp == 0x111C2u || cp == 0x111C3u ||
           cp == 0x113D1u || cp == 0x1193Fu || cp == 0x11941u ||
           (cp >= 0x11A84u && cp <= 0x11A89u) || cp == 0x11D46u || cp == 0x11F02u;
}

// Whether a focus-strip update with no focused box should close the keyboard or cancel paste:
// true when a focused box lost focus, when the strip appeared or disappeared (entering the world,
// a loading screen, or hiding the UI), or when the keyboard is up while known unfocused.
static inline BOOL sp_kb_unfocused_should_cancel(BOOL hadBox, BOOL wasKnown, BOOL known, BOOL keyboardUp) {
    return hadBox || (known != wasKnown) || (known && keyboardUp);
}

// Whether a non-null focus-strip update is the same edit box resizing (e.g. a multi-line chat,
// macro, or mail box wrapping to another line during a paste) rather than a newly focused box.
// SPKeyboard.lua increments `focusCalls` (mod 256) on Lua SetFocus calls, so a changed counter
// always rules a resize out (new box or explicit Say re-focus). A value of -1 means the counter is
// unavailable (unfocused or missing byte) and falls back to geometry alone. Native focus paths
// (clicks or autoFocus on show) do not increment the counter, so an unchanged counter must also match
// vertical-resize geometry (same x and width, plus same top for downward growth or same bottom for
// upward growth, within 2 pt quantization tolerance). A center-anchored box whose top and bottom
// both move fails closed as a new box.
static inline BOOL sp_kb_is_same_box_resize(BOOL hadBox,
                                            int prevFocusCalls,
                                            int focusCalls,
                                            double prevMinX, double prevMinY, double prevMaxY, double prevW,
                                            double newMinX, double newMinY, double newMaxY, double newW) {
    if (!hadBox) return NO;
    if (prevFocusCalls >= 0 && focusCalls >= 0 && focusCalls != prevFocusCalls) return NO;
    double dx = prevMinX > newMinX ? prevMinX - newMinX : newMinX - prevMinX;
    double dw = prevW > newW ? prevW - newW : newW - prevW;
    double dTop = prevMinY > newMinY ? prevMinY - newMinY : newMinY - prevMinY;
    double dBot = prevMaxY > newMaxY ? prevMaxY - newMaxY : newMaxY - prevMaxY;
    return dx <= 2.0 && dw <= 2.0 && (dTop <= 2.0 || dBot <= 2.0);
}

// Sanitizes raw clipboard UTF-16 code units into `out` (up to `outCap` units), returning units written.
// Pass `inTruncated = true` when the caller already clamped `in` to SP_KB_PASTE_MAX_SCAN from a longer
// source string. If `outMaySplitCluster` is non-NULL, sets it to true iff truncation (either
// `inTruncated` or `outCap`) stopped immediately after non-whitespace output with no separating
// whitespace or line break, so the final composed character in `out` may have been cut mid-cluster.
// When `outCap` caused that stop and `outStoppedCp` is non-NULL, stores the first dropped surviving
// Unicode scalar so the caller can test whether it actually extends the final composed cluster.
// - Scans at most SP_KB_PASTE_MAX_SCAN input units so huge clipboards stay bounded in time and stack.
// - Drops unpaired UTF-16 surrogates, C0/C1 control characters (0x00..0x1F, 0x7F..0x9F), AppKit's
//   function-key Private Use Area (0xF700..0xF8FF), BOM (0xFEFF), Unicode noncharacters, and
//   invisible bidi/zero-width format controls (preserving U+200D ZWJ and U+FE0F for composed emoji).
// - Trims leading and trailing spaces (U+0020, U+00A0), strips leading and trailing line breaks and
//   tabs (\n, \r, \t, \v, \f, U+0085, U+2028, U+2029), and collapses internal line-break/tab runs to
//   a single ASCII space unless adjacent to an existing space, so pasting never fires Return or Tab.
static inline size_t sp_kb_sanitize_utf16(const unichar *_Nullable in,
                                          size_t inLen,
                                          bool inTruncated,
                                          unichar *_Nullable out,
                                          size_t outCap,
                                          bool *_Nullable outMaySplitCluster,
                                          uint32_t *_Nullable outStoppedCp) {
    if (outMaySplitCluster) *outMaySplitCluster = false;
    if (outStoppedCp) *outStoppedCp = 0;
    if (!in || !inLen || !out || !outCap) return 0;

    bool scanClamped = inTruncated;
    if (inLen > SP_KB_PASTE_MAX_SCAN) {
        inLen = SP_KB_PASTE_MAX_SCAN;
        scanClamped = true;
    }

    size_t outLen = 0;
    bool pendingSpace = false;
    bool stoppedAtCap = false;
    bool splitAtCap = false;
    uint32_t stoppedCp = 0;
    uint32_t lastCp = 0;

    for (size_t i = 0; i < inLen;) {
        uint16_t u = in[i];
        uint32_t cp;
        if (u >= 0xD800u && u <= 0xDBFFu) {
            if (i + 1 < inLen && in[i + 1] >= 0xDC00u && in[i + 1] <= 0xDFFFu) {
                cp = 0x10000u + (((uint32_t)(u - 0xD800u) << 10) | (uint32_t)(in[i + 1] - 0xDC00u));
                i += 2;
            } else {
                i += 1;  // unpaired high surrogate
                continue;
            }
        } else if (u >= 0xDC00u && u <= 0xDFFFu) {
            i += 1;  // unpaired low surrogate
            continue;
        } else {
            cp = u;
            i += 1;
        }

        // Leading ASCII/NBSP spaces are trimmed (e.g. a copied authenticator code with surrounding spaces).
        if (outLen == 0 && (cp == ' ' || cp == 0x00A0u)) continue;

        if (cp == '\n' || cp == '\r' || cp == '\t' || cp == '\v' || cp == '\f' ||
            cp == 0x0085u || cp == 0x2028u || cp == 0x2029u) {
            if (outLen > 0) pendingSpace = true;
            continue;
        }
        if (cp < 0x20u || (cp >= 0x7Fu && cp <= 0x9Fu) ||
            (cp <= 0xFFFFu && sp_kb_is_function_key_char((unichar)cp)) ||
            cp == 0x00ADu || cp == 0x061Cu || cp == 0xFEFFu ||
            (cp >= 0xFDD0u && cp <= 0xFDEFu) || (cp & 0xFFFFu) >= 0xFFFEu ||
            cp == 0x200Bu || cp == 0x200Cu || cp == 0x200Eu || cp == 0x200Fu ||
            (cp >= 0x202Au && cp <= 0x202Eu) || (cp >= 0x2060u && cp <= 0x2064u) ||
            (cp >= 0x2066u && cp <= 0x2069u) || (cp >= 0xFFF9u && cp <= 0xFFFBu)) {
            continue;
        }

        bool prevSpace = outLen > 0 && (out[outLen - 1] == ' ' || out[outLen - 1] == 0x00A0u);
        bool currSpace = (cp == ' ' || cp == 0x00A0u);
        size_t space = 0;
        if (pendingSpace) {
            pendingSpace = false;
            if (currSpace && prevSpace) continue;
            if (!currSpace && !prevSpace) space = 1;
        }

        size_t need = cp > 0xFFFFu ? 2u : 1u;
        if (outLen + space + need > outCap) {
            stoppedAtCap = true;
            // Only flag a potential mid-cluster split when no whitespace/line-break boundary
            // separated the last written unit from the dropped scalar (Prepend scalars also
            // join with a following space under UAX #29 GB9b).
            if (space == 0 && !prevSpace && (!currSpace || (outLen > 0 && sp_kb_is_prepend_cp(lastCp)))) {
                splitAtCap = true;
                stoppedCp = cp;
            }
            break;
        }

        if (space) out[outLen++] = ' ';
        if (cp <= 0xFFFFu) {
            out[outLen++] = (unichar)cp;
        } else {
            uint32_t v = cp - 0x10000u;
            out[outLen++] = (unichar)(0xD800u + (v >> 10));
            out[outLen++] = (unichar)(0xDC00u + (v & 0x3FFu));
        }
        lastCp = cp;
    }

    size_t beforeTrim = outLen;
    while (outLen > 0 && (out[outLen - 1] == ' ' || out[outLen - 1] == 0x00A0u)) outLen--;
    bool trailingWhitespace = pendingSpace || outLen < beforeTrim;
    bool maySplit = outLen > 0 && !trailingWhitespace && (stoppedAtCap ? splitAtCap : scanClamped);
    if (outMaySplitCluster) *outMaySplitCluster = maySplit;
    if (outStoppedCp) *outStoppedCp = (maySplit && stoppedAtCap) ? stoppedCp : 0;
    return outLen;
}

SP_KB_LINKAGE unsigned short sp_kb_code(NSString *ch);
SP_KB_LINKAGE NSUInteger sp_kb_scalars(NSString *s);
SP_KB_LINKAGE NSString *sp_kb_after_key(NSString *s, unsigned short keyCode, NSString *chars);
SP_KB_LINKAGE void sp_kb_sync_diff(NSString *sent, NSString *line, NSUInteger *outBackspaces, NSUInteger *outPrefixEnd);
SP_KB_LINKAGE NSUInteger sp_kb_paste_room(NSUInteger pendingCount);
SP_KB_LINKAGE BOOL sp_kb_paste_dispatch(NSString *_Nullable text,
                                        NSUInteger (^_Nullable prepare)(void),
                                        void (^emit)(unsigned short keyCode, NSString *ch));

// Removes any unread paste-tainted key-down events (and their paired unread key-ups) from `events`,
// while preserving key-up events whose matching key-down was already dequeued by the game. Sets
// `*outDroppedAny` (when non-NULL) to YES if any unread paste-tainted event was removed. Returns YES
// if `downPasteSeq` itself was still unread and removed.
SP_KB_LINKAGE BOOL sp_kb_drop_unread_paste_events(NSMutableArray *events,
                                                  uint64_t downPasteSeq,
                                                  uint64_t (^pasteSeqOf)(id event),
                                                  BOOL (^isDownOf)(id event),
                                                  BOOL *_Nullable outDroppedAny);

// Returns YES if any unread paste-tainted key-down event (`pasteSeq != 0`) is sitting in `events`.
SP_KB_LINKAGE BOOL sp_kb_has_unread_paste_down(NSArray *events,
                                               uint64_t (^pasteSeqOf)(id event),
                                               BOOL (^isDownOf)(id event));

// Returns YES if any unread Return (or Keypad Enter) key event (down or up) is sitting in `events`.
SP_KB_LINKAGE BOOL sp_kb_has_unread_return_event(NSArray *events,
                                                 unsigned short (^keyCodeOf)(id event),
                                                 BOOL (^isKeyEventOf)(id event));

// Immutable record of one queued or currently down key press.
@interface SPKBKeyEvent : NSObject
@property (nonatomic, readonly) unsigned short keyCode;
@property (nonatomic, copy, readonly) NSString *characters;
@property (nonatomic, readonly) SPKBPressKind kind;
@property (nonatomic, readonly) uint64_t pasteSeq;  // non-zero on paste presses and presses queued behind active/unread paste; 0 otherwise
@end

// The on-screen keyboard's key-press queue, sync state, and paste controller. Event delivery,
// unread-event inspection/pruning, and the 30 ms tick timer are injected so spkeyboard.m posts unlogged
// SPEvents on the main queue while unit tests drive ticks deterministically and inspect posted
// events and logs directly.
@interface SPKeyboardQueue : NSObject
@property (nonatomic, copy, readonly) NSString *sent;
@property (nonatomic, readonly) NSUInteger pendingCount;
@property (nonatomic, readonly) NSUInteger revocableCount;
@property (nonatomic, readonly) NSUInteger targetGen;
@property (nonatomic, readonly) BOOL hasKeyDown;
@property (nonatomic, readonly) BOOL hasPendingReturn;
@property (nonatomic, readonly) BOOL hasPendingPaste;
@property (nonatomic, readonly, getter=isPasting) BOOL pasting;
@property (nonatomic) BOOL pastePaused;

- (instancetype)initWithPostEvent:(void (^)(BOOL isDown, unsigned short keyCode, NSString *characters, uint64_t pasteSeq))postEvent
                  dropUnreadPaste:(BOOL (^_Nullable)(uint64_t downPasteSeq, BOOL *_Nullable outDroppedAny))dropUnreadPaste
                   hasUnreadPaste:(BOOL (^_Nullable)(void))hasUnreadPaste
                  hasUnreadReturn:(BOOL (^_Nullable)(void))hasUnreadReturn
                     scheduleTick:(void (^)(NSUInteger tickGen))scheduleTick;

- (void)pressKeyCode:(unsigned short)keyCode characters:(NSString *)characters kind:(SPKBPressKind)kind;
- (void)pressBackspaceSynced:(BOOL)synced;
- (void)pressReturn;
- (void)typeString:(NSString *)s;
- (void)tick;
- (void)tickIfGeneration:(NSUInteger)tickGen;
- (void)keep;
- (void)takeBack;
- (void)forgetSent;
- (void)discardSent;
- (void)syncLine:(NSString *)line;
- (void)bumpTargetGen;
- (void)targetChanged;
- (BOOL)pasteWithIsActive:(BOOL (^_Nullable)(void))isActive
            readClipboard:(NSString *_Nullable (^_Nullable)(void))readClipboard
           beforeDispatch:(void (^_Nullable)(void))beforeDispatch
                      log:(void (^_Nullable)(NSString *message))log;
@end

NS_ASSUME_NONNULL_END

#endif
