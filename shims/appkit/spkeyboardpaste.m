// Implementation of the on-screen keyboard's paste sanitization dispatcher, US key-code mapping,
// and key-queue state machine (spkeyboardpaste.h). #included by spkeyboard.m (on iPhone/iPad) and
// compiled directly into SPCompanionTests (on macOS).

#import "spkeyboardpaste.h"

NS_ASSUME_NONNULL_BEGIN

// A US key for each printable ASCII character, as the game's bindings know them; the character itself
// rides in the event, so the game's text is what was typed whatever key it names. No Shift goes with a
// capital or a symbol: the game's text comes from the characters, and a capital the keyboard made on its
// own (the start of a sentence) shouldn't turn a binding into its Shift one.
SP_KB_LINKAGE unsigned short sp_kb_code(NSString *ch) {
    static const char plain[] = "`1234567890-=qwertyuiop[]\\asdfghjkl;'zxcvbnm,./ ";
    static const char shifted[] = "~!@#$%^&*()_+QWERTYUIOP{}|ASDFGHJKL:\"ZXCVBNM<>? ";
    static const uint8_t codes[] = {
        0x32, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19, 0x1D, 0x1B, 0x18,  // ` 1-0 - =
        0x0C, 0x0D, 0x0E, 0x0F, 0x11, 0x10, 0x20, 0x22, 0x1F, 0x23, 0x21, 0x1E, 0x2A,  // q-p [ ] backslash
        0x00, 0x01, 0x02, 0x03, 0x05, 0x04, 0x26, 0x28, 0x25, 0x29, 0x27,              // a-l ; '
        0x06, 0x07, 0x08, 0x09, 0x0B, 0x2D, 0x2E, 0x2B, 0x2F, 0x2C, 0x31,              // z-m , . / space
    };
    _Static_assert(sizeof plain - 1 == sizeof codes && sizeof shifted - 1 == sizeof codes,
                   "one key code per character");
    if (ch.length != 1) return SP_KB_NO_KEY;
    unichar c = [ch characterAtIndex:0];
    if (c < 0x20 || c > 0x7E) return SP_KB_NO_KEY;
    const char *p = strchr(plain, (int)c), *q = strchr(shifted, (int)c);
    return p ? codes[p - plain] : q ? codes[q - shifted] : SP_KB_NO_KEY;
}

// Backspaces for the end of what was sent: one per Unicode scalar, as the game's box deletes.
SP_KB_LINKAGE NSUInteger sp_kb_scalars(NSString *s) {
    return [s lengthOfBytesUsingEncoding:NSUTF32LittleEndianStringEncoding] / 4;
}

// s after a press of sp_sync's: Backspace takes off the last Unicode scalar, as the game's box deletes.
SP_KB_LINKAGE NSString *sp_kb_after_key(NSString *s, unsigned short keyCode, NSString *chars) {
    if (keyCode != SP_KB_BACKSPACE_KEY) return [s stringByAppendingString:chars];
    NSUInteger n = s.length;
    if (!n) return s;
    BOOL pair = n >= 2 && CFStringIsSurrogateLowCharacter([s characterAtIndex:n - 1]) &&
                CFStringIsSurrogateHighCharacter([s characterAtIndex:n - 2]);
    return [s substringToIndex:n - (pair ? 2 : 1)];
}

// Longest common composed-character prefix between `sent` and `line`, and the Backspace count needed to
// trim `sent` back to it.
SP_KB_LINKAGE void sp_kb_sync_diff(NSString *sent, NSString *line, NSUInteger *outBackspaces, NSUInteger *outPrefixEnd) {
    NSUInteger p = 0, n = MIN(line.length, sent.length);
    while (p < n && [line characterAtIndex:p] == [sent characterAtIndex:p]) p++;
    if (p < sent.length) p = MIN(p, [sent rangeOfComposedCharacterSequenceAtIndex:p].location);
    if (p < line.length) p = MIN(p, [line rangeOfComposedCharacterSequenceAtIndex:p].location);
    *outBackspaces = sp_kb_scalars([sent substringFromIndex:p]);
    *outPrefixEnd = p;
}

// How many composed characters one Paste tap may append given the current pending key queue depth.
SP_KB_LINKAGE NSUInteger sp_kb_paste_room(NSUInteger pendingCount) {
    if (pendingCount >= SP_KB_PASTE_MAX_QUEUE) return 0;
    NSUInteger room = SP_KB_PASTE_MAX_QUEUE - pendingCount;
    return room < SP_KB_PASTE_MAX_CHARS ? room : SP_KB_PASTE_MAX_CHARS;
}

// Sanitizes `text` and dispatches each composed character sequence to `emit` as (Mac key code, text).
// When the UTF-16 cap stops mid-content without a separating space or line break, probes the first
// dropped surviving scalar via UAX #29 composed-sequence bounds and drops the final cluster iff it
// was actually split (keeping complete clusters that ended right at the boundary); when the scan cap
// clamps without lookahead, drops the potentially split final cluster conservatively. `prepare` runs
// only when safe non-empty text will be emitted and returns the permitted character budget (0 cancels
// dispatch); nil defaults to SP_KB_PASTE_MAX_CHARS. Stack buffers are unconditionally zeroed with
// memset_s before returning (best effort: immutable NSString copies are freed unzeroed by ARC).
SP_KB_LINKAGE BOOL sp_kb_paste_dispatch(NSString *_Nullable text,
                                        NSUInteger (^_Nullable prepare)(void),
                                        void (^emit)(unsigned short keyCode, NSString *ch)) {
    if (!text.length || !emit) return NO;

    unichar raw[SP_KB_PASTE_MAX_SCAN];
    unichar clean[SP_KB_PASTE_MAX_UNITS + 2];  // +2 for optional lookahead scalar at the UTF-16 cap
    __block BOOL emittedAny = NO;

    @try {
        NSUInteger rawLen = MIN(text.length, (NSUInteger)SP_KB_PASTE_MAX_SCAN);
        bool scanTruncated = text.length > SP_KB_PASTE_MAX_SCAN;
        [text getCharacters:raw range:NSMakeRange(0, rawLen)];
        bool maySplitCluster = false;
        uint32_t stoppedCp = 0;
        size_t cleanLen = sp_kb_sanitize_utf16(raw, rawLen, scanTruncated, clean, SP_KB_PASTE_MAX_UNITS,
                                               &maySplitCluster, &stoppedCp);
        sp_kb_zero_utf16(raw, SP_KB_PASTE_MAX_SCAN);

        if (cleanLen > 0) {
            size_t probeLen = 0;
            if (maySplitCluster && stoppedCp != 0) {
                if (stoppedCp <= 0xFFFFu) {
                    clean[cleanLen] = (unichar)stoppedCp;
                    probeLen = 1;
                } else {
                    uint32_t v = stoppedCp - 0x10000u;
                    clean[cleanLen] = (unichar)(0xD800u + (v >> 10));
                    clean[cleanLen + 1] = (unichar)(0xDC00u + (v & 0x3FFu));
                    probeLen = 2;
                }
            }
            // Drain this pool before the outer @finally zeroes `clean`, so the no-copy view never
            // outlives or sees a wiped buffer even if `prepare` or `emit` throws.
            @autoreleasepool {
                NSString *view = [[NSString alloc] initWithCharactersNoCopy:clean
                                                                     length:cleanLen + probeLen
                                                               freeWhenDone:NO];
                const unichar *cleanPtr = clean;
                @try {
                    NSUInteger safeLen = cleanLen;
                    if (maySplitCluster && safeLen > 0) {
                        NSRange lastCluster = [view rangeOfComposedCharacterSequenceAtIndex:safeLen - 1];
                        if (probeLen == 0 || NSMaxRange(lastCluster) > safeLen) {
                            safeLen = lastCluster.location;
                        }
                        // Foundation's rangeOfComposedCharacterSequenceAtIndex: omits UAX #29 GB9b
                        // (Prepend x); trim any trailing Prepend scalar left stranded by truncation.
                        while (safeLen > 0) {
                            uint32_t tailCp = clean[safeLen - 1];
                            NSUInteger tailUnits = 1;
                            if (safeLen >= 2 && tailCp >= 0xDC00u && tailCp <= 0xDFFFu &&
                                clean[safeLen - 2] >= 0xD800u && clean[safeLen - 2] <= 0xDBFFu) {
                                tailCp = 0x10000u + (((uint32_t)(clean[safeLen - 2] - 0xD800u) << 10) | (tailCp - 0xDC00u));
                                tailUnits = 2;
                            }
                            if (!sp_kb_is_prepend_cp(tailCp)) break;
                            safeLen -= tailUnits;
                        }
                        while (safeLen > 0 && (clean[safeLen - 1] == ' ' || clean[safeLen - 1] == 0x00A0u)) safeLen--;
                    }
                    if (safeLen > 0) {
                        NSUInteger limit = prepare ? prepare() : SP_KB_PASTE_MAX_CHARS;
                        if (limit > SP_KB_PASTE_MAX_CHARS) limit = SP_KB_PASTE_MAX_CHARS;
                        if (limit > 0) {
                            __block NSUInteger count = 0;
                            // SubstringNotRequired avoids substring slices that could alias `clean`.
                            [view enumerateSubstringsInRange:NSMakeRange(0, safeLen)
                                                     options:NSStringEnumerationByComposedCharacterSequences |
                                                             NSStringEnumerationSubstringNotRequired
                                                  usingBlock:^(NSString *_Nullable unused, NSRange r, NSRange er, BOOL *stop) {
                                (void)unused;
                                (void)er;
                                if (count >= limit) {
                                    *stop = YES;
                                    return;
                                }
                                NSString *ch = [NSString stringWithCharacters:cleanPtr + r.location length:r.length];
                                emit(sp_kb_code(ch), ch);
                                count++;
                                emittedAny = YES;
                            }];
                        }
                    }
                } @finally {
                    view = nil;
                }
            }
        }
    } @finally {
        sp_kb_zero_utf16(raw, SP_KB_PASTE_MAX_SCAN);
        sp_kb_zero_utf16(clean, SP_KB_PASTE_MAX_UNITS + 2);
    }
    return emittedAny;
}

SP_KB_LINKAGE BOOL sp_kb_drop_unread_paste_events(NSMutableArray *events,
                                                  uint64_t downPasteSeq,
                                                  uint64_t (^pasteSeqOf)(id event),
                                                  BOOL (^isDownOf)(id event),
                                                  BOOL *_Nullable outDroppedAny) {
    if (outDroppedAny) *outDroppedAny = NO;
    if (!events.count) return NO;
    NSMutableSet<NSNumber *> *dropped = nil;
    for (id event in events) {
        uint64_t seq = pasteSeqOf(event);
        if (seq && isDownOf(event)) {
            if (!dropped) dropped = [NSMutableSet set];
            [dropped addObject:@(seq)];
        }
    }
    if (!dropped.count) return NO;
    NSIndexSet *indices = [events indexesOfObjectsPassingTest:^BOOL(id event, NSUInteger idx, BOOL *stop) {
        (void)idx;
        (void)stop;
        uint64_t seq = pasteSeqOf(event);
        return seq != 0 && [dropped containsObject:@(seq)];
    }];
    [events removeObjectsAtIndexes:indices];
    if (outDroppedAny) *outDroppedAny = YES;
    return downPasteSeq != 0 && [dropped containsObject:@(downPasteSeq)];
}

SP_KB_LINKAGE BOOL sp_kb_has_unread_paste_down(NSArray *events,
                                               uint64_t (^pasteSeqOf)(id event),
                                               BOOL (^isDownOf)(id event)) {
    for (id event in events) {
        if (pasteSeqOf(event) != 0 && isDownOf(event)) return YES;
    }
    return NO;
}

SP_KB_LINKAGE BOOL sp_kb_has_unread_return_event(NSArray *events,
                                                 unsigned short (^keyCodeOf)(id event),
                                                 BOOL (^isKeyEventOf)(id event)) {
    for (id event in events) {
        if (!isKeyEventOf(event)) continue;
        unsigned short kc = keyCodeOf(event);
        if (kc == SP_KB_RETURN_KEY || kc == 0x4Cu) return YES;
    }
    return NO;
}

@implementation SPKBKeyEvent
- (instancetype)initWithKeyCode:(unsigned short)keyCode
                     characters:(NSString *)characters
                           kind:(SPKBPressKind)kind
                       pasteSeq:(uint64_t)pasteSeq {
    if (!(self = [super init])) return nil;
    _keyCode = keyCode;
    _characters = [characters copy];
    _kind = kind;
    _pasteSeq = pasteSeq;
    return self;
}
@end

@implementation SPKeyboardQueue {
    NSMutableArray<SPKBKeyEvent *> *_pending;
    NSUInteger _revocable;
    NSString *_sent;
    SPKBKeyEvent *_Nullable _down;
    NSUInteger _targetGen;
    NSUInteger _tickGen;
    uint64_t _nextPasteSeq;
    BOOL _pasting;
    BOOL _pastePaused;
    void (^_postEvent)(BOOL isDown, unsigned short keyCode, NSString *characters, uint64_t pasteSeq);
    BOOL (^_Nullable _dropUnreadPaste)(uint64_t downPasteSeq, BOOL *_Nullable outDroppedAny);
    BOOL (^_Nullable _hasUnreadPaste)(void);
    BOOL (^_Nullable _hasUnreadReturn)(void);
    void (^_scheduleTick)(NSUInteger tickGen);
}

- (instancetype)initWithPostEvent:(void (^)(BOOL isDown, unsigned short keyCode, NSString *characters, uint64_t pasteSeq))postEvent
                  dropUnreadPaste:(BOOL (^_Nullable)(uint64_t downPasteSeq, BOOL *_Nullable outDroppedAny))dropUnreadPaste
                   hasUnreadPaste:(BOOL (^_Nullable)(void))hasUnreadPaste
                  hasUnreadReturn:(BOOL (^_Nullable)(void))hasUnreadReturn
                     scheduleTick:(void (^)(NSUInteger tickGen))scheduleTick {
    if (!(self = [super init])) return nil;
    _pending = [NSMutableArray array];
    _sent = @"";
    _nextPasteSeq = 1;
    _postEvent = [postEvent copy];
    _dropUnreadPaste = [dropUnreadPaste copy];
    _hasUnreadPaste = [hasUnreadPaste copy];
    _hasUnreadReturn = [hasUnreadReturn copy];
    _scheduleTick = [scheduleTick copy];
    return self;
}

- (NSString *)sent { return _sent; }
- (NSUInteger)pendingCount { return _pending.count; }
- (NSUInteger)revocableCount { return _revocable; }
- (NSUInteger)targetGen { return _targetGen; }
- (BOOL)hasKeyDown { return _down != nil; }
- (BOOL)isPasting { return _pasting; }
- (BOOL)pastePaused { return _pastePaused; }

- (void)setPastePaused:(BOOL)paused {
    if (_pastePaused == paused) return;
    _pastePaused = paused;
    if (!_pastePaused && !_down && _pending.count) [self tick];
}

- (BOOL)hasPendingReturn {
    if (_down && _down.keyCode == SP_KB_RETURN_KEY && _down.kind == SPKBPressKey) return YES;
    for (SPKBKeyEvent *e in _pending)
        if (e.keyCode == SP_KB_RETURN_KEY && e.kind == SPKBPressKey) return YES;
    return _hasUnreadReturn ? _hasUnreadReturn() : NO;
}

- (BOOL)hasPendingPaste {
    for (SPKBKeyEvent *e in _pending)
        if (e.pasteSeq != 0) return YES;
    return NO;
}

// The presses still waiting can't be taken back: they'll go out, and _sent is what they leave.
- (void)keep {
    for (NSUInteger i = _pending.count - _revocable; i < _pending.count; i++)
        _sent = sp_kb_after_key(_sent, _pending[i].keyCode, _pending[i].characters);
    _revocable = 0;
}

// sp_sync's presses not yet gone out, dropped: _sent is then what the game will hold.
- (void)takeBack {
    if (!_revocable) return;
    [_pending removeObjectsInRange:NSMakeRange(_pending.count - _revocable, _revocable)];
    _revocable = 0;
}

- (void)forgetSent {
    [self keep];
    _sent = @"";
}

- (void)discardSent {
    [self takeBack];
    _sent = @"";
}

- (void)tick {
    [self tickIfGeneration:_tickGen];
}

// Posts KeyUp for any key currently down (leaving previously posted KeyDown events immutable), then
// pops and posts the next pending KeyDown and asks the host to schedule the next 30 ms tick. Stale
// timers from a cancelled paste whose unread KeyDown was dropped are ignored via `tickGen`. While
// `pastePaused` is YES (e.g. a missing focus strip frame before the strip-gone debounce completes),
// any already-down key still releases cleanly, and paste-tainted pending presses pause until resumed
// or cancelled.
- (void)tickIfGeneration:(NSUInteger)tickGen {
    if (tickGen != _tickGen) return;
    if (_down) {
        SPKBKeyEvent *prev = _down;
        _down = nil;
        _postEvent(NO, prev.keyCode, prev.characters, prev.pasteSeq);
    }
    if (!_pending.count) return;
    if (_pastePaused && _pending.firstObject.pasteSeq != 0) return;
    SPKBKeyEvent *next = _pending.firstObject;
    if (_revocable == _pending.count) {  // one of sp_sync's, going out for good
        _sent = sp_kb_after_key(_sent, next.keyCode, next.characters);
        _revocable--;
    }
    [_pending removeObjectAtIndex:0];
    _down = next;
    _postEvent(YES, next.keyCode, next.characters, next.pasteSeq);
    _scheduleTick(++_tickGen);
}

- (void)pressKeyCode:(unsigned short)keyCode characters:(NSString *)characters kind:(SPKBPressKind)kind {
    BOOL behindPaste = (kind == SPKBPressPaste) ||
                       (_down && _down.pasteSeq != 0) ||
                       (_pending.lastObject.pasteSeq != 0) ||
                       (_hasUnreadPaste && _hasUnreadPaste());
    uint64_t seq = behindPaste ? _nextPasteSeq++ : 0;
    SPKBKeyEvent *e = [[SPKBKeyEvent alloc] initWithKeyCode:keyCode characters:characters kind:kind pasteSeq:seq];
    if (kind == SPKBPressSynced) _revocable++;
    else [self keep];
    if (kind == SPKBPressKey && keyCode == SP_KB_RETURN_KEY) _targetGen++;
    [_pending addObject:e];
    if (!_down) [self tick];
}

- (void)pressBackspaceSynced:(BOOL)synced {
    unichar c = 0x7F;
    [self pressKeyCode:SP_KB_BACKSPACE_KEY
            characters:[NSString stringWithCharacters:&c length:1]
                  kind:synced ? SPKBPressSynced : SPKBPressKey];
}

- (void)pressReturn {
    [self pressKeyCode:SP_KB_RETURN_KEY characters:@"\r" kind:SPKBPressKey];
}

// One press per character as the reader sees it (an emoji with its skin tone is one).
- (void)typeString:(NSString *)s {
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length) options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString *ch, NSRange r, NSRange er, BOOL *stop) {
        (void)r;
        (void)er;
        (void)stop;
        [self pressKeyCode:sp_kb_code(ch) characters:ch kind:SPKBPressSynced];
    }];
}

- (void)syncLine:(NSString *)line {
    [self takeBack];
    NSUInteger backspaces = 0, p = 0;
    sp_kb_sync_diff(_sent, line, &backspaces, &p);
    for (NSUInteger i = backspaces; i > 0; i--) [self pressBackspaceSynced:YES];
    [self typeString:[line substringFromIndex:p]];
}

- (void)bumpTargetGen {
    _targetGen++;
}

// Target changed (box lost focus, another box gained focus, the game was touched, involuntary close,
// or backgrounding): bump targetGen, drop any unread paste-tainted key-downs (including Return or
// typing queued behind an active/unread paste) already sitting in the AppKit event queue (invalidating
// `_down` and its timer if the active down was still unread, else keeping `_down` with pasteSeq=0 so
// its paired KeyUp still fires without tainting the next target), and drop unsent pasted presses plus
// anything queued behind them. Resets `_sent` whenever pending or unread paste-tainted presses are
// dropped.
- (void)targetChanged {
    _targetGen++;
    BOOL activePasteDown = (_down && _down.pasteSeq != 0);
    BOOL droppedUnread = NO;
    if (_dropUnreadPaste && _dropUnreadPaste(_down ? _down.pasteSeq : 0, &droppedUnread)) {
        _down = nil;
        _tickGen++;
        droppedUnread = YES;
    } else if (activePasteDown && _down) {
        _down = [[SPKBKeyEvent alloc] initWithKeyCode:_down.keyCode
                                           characters:_down.characters
                                                 kind:_down.kind
                                             pasteSeq:0];
    }
    NSUInteger firstPaste = activePasteDown ? 0 : NSNotFound;
    if (firstPaste == NSNotFound) {
        for (NSUInteger i = 0; i < _pending.count; i++) {
            if (_pending[i].pasteSeq != 0) {
                firstPaste = i;
                break;
            }
        }
    }
    if (firstPaste != NSNotFound && firstPaste < _pending.count) {
        [_pending removeObjectsInRange:NSMakeRange(firstPaste, _pending.count - firstPaste)];
        _revocable = 0;
        _sent = @"";
    } else if (droppedUnread) {
        _revocable = 0;
        _sent = @"";
    }
}

// Explicit user-initiated paste. Logs only fixed content-free messages, never clipboard text,
// lengths, counts, or whether the clipboard was empty or denied.
- (BOOL)pasteWithIsActive:(BOOL (^_Nullable)(void))isActive
            readClipboard:(NSString *_Nullable (^_Nullable)(void))readClipboard
           beforeDispatch:(void (^_Nullable)(void))beforeDispatch
                      log:(void (^_Nullable)(NSString *message))log {
    if (_pasting) return NO;
    if (log) log(@"Paste");
    if (self.hasPendingReturn) {
        if (log) log(@"Paste: ignored (Return pending)");
        return NO;
    }
    if (isActive && !isActive()) {
        if (log) log(@"Paste: ignored (no active box)");
        return NO;
    }
    if (!sp_kb_paste_room(_pending.count)) {
        if (log) log(@"Paste: ignored (queue full)");
        return NO;
    }

    NSUInteger gen = _targetGen;
    _pasting = YES;
    @try {
        @autoreleasepool {
            NSString *raw = readClipboard ? readClipboard() : nil;
            // Checked before inspecting `raw` so diagnostic lines reflect UI focus state only.
            if (isActive && !isActive()) {
                if (log) log(@"Paste: keyboard closed during the prompt");
                return NO;
            }
            if (_targetGen != gen || self.hasPendingReturn) {
                if (log) log(@"Paste: target changed during the prompt");
                return NO;
            }
            if (!raw.length) return NO;
            BOOL ok = sp_kb_paste_dispatch(raw, ^NSUInteger {
                if ((isActive && !isActive()) || self->_targetGen != gen || self.hasPendingReturn) return 0;
                if (beforeDispatch) beforeDispatch();
                if ((isActive && !isActive()) || self->_targetGen != gen || self.hasPendingReturn) return 0;
                return sp_kb_paste_room(self->_pending.count);
            }, ^(unsigned short keyCode, NSString *ch) {
                [self pressKeyCode:keyCode characters:ch kind:SPKBPressPaste];
            });
            raw = nil;
            return ok;
        }
    } @finally {
        _pasting = NO;
    }
}
@end

NS_ASSUME_NONNULL_END
