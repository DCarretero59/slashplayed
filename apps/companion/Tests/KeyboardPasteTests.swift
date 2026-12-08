import XCTest

/// The on-screen keyboard's paste sanitization, US key-code mapping, production key queue
/// (SPKeyboardQueue), unread AppKit event pruning, and zero-secret logging invariants
/// (shims/appkit/spkeyboardpaste.h, shims/appkit/spkeyboardpaste.m, shims/appkit/spkeyboard.m,
/// and shims/appkit/spevent.m).
final class KeyboardPasteTests: XCTestCase {
    private struct KeyPress: Equatable {
        let code: UInt16
        let chars: String
    }

    /// Mutable ObjC event object mirroring SPEvent in spevent.m so tests can simulate sp_events,
    /// delayed client dequeue, unread paste-down pruning, and post-delivery immutability.
    private final class FakeSPEvent: NSObject {
        var isKeyEvent: Bool
        var isDown: Bool
        var code: UInt16
        var chars: String?
        var pasteSeq: UInt64
        init(isDown: Bool, code: UInt16, chars: String, pasteSeq: UInt64, isKeyEvent: Bool = true) {
            self.isKeyEvent = isKeyEvent
            self.isDown = isDown
            self.code = code
            self.chars = chars
            self.pasteSeq = pasteSeq
        }
    }

    /// Drives the real SPKeyboardQueue against a fake AppKit event queue (`sp_events`) and a
    /// game client consumer (`delivered`), with explicit tick scheduling and dequeue control.
    private final class QueueHarness {
        let appKitEvents = NSMutableArray()  // unread sp_events waiting for nextEventMatchingMask:
        var delivered: [FakeSPEvent] = []    // events already dequeued and seen by the game
        var scheduledTickGens: [UInt] = []
        var queue: SPKeyboardQueue!

        init() {
            let events = appKitEvents
            queue = SPKeyboardQueue(
                postEvent: { isDown, code, chars, pasteSeq in
                    events.add(FakeSPEvent(isDown: isDown, code: code, chars: chars, pasteSeq: pasteSeq))
                },
                dropUnreadPaste: { downPasteSeq, outDroppedAny in
                    sp_kb_drop_unread_paste_events(
                        events,
                        downPasteSeq,
                        { ($0 as! FakeSPEvent).pasteSeq },
                        { ($0 as! FakeSPEvent).isDown },
                        outDroppedAny
                    )
                },
                hasUnreadPaste: {
                    sp_kb_has_unread_paste_down(
                        events as [AnyObject],
                        { ($0 as! FakeSPEvent).pasteSeq },
                        { ($0 as! FakeSPEvent).isDown }
                    )
                },
                hasUnreadReturn: {
                    sp_kb_has_unread_return_event(
                        events as [AnyObject],
                        { ($0 as! FakeSPEvent).code },
                        { ($0 as! FakeSPEvent).isKeyEvent }
                    )
                },
                scheduleTick: { [weak self] tickGen in
                    self?.scheduledTickGens.append(tickGen)
                }
            )
        }

        /// Dequeues all unread AppKit events into `delivered`, simulating the game pumping events.
        func pumpClient() {
            while appKitEvents.count > 0 {
                let ev = appKitEvents.object(at: 0) as! FakeSPEvent
                appKitEvents.removeObject(at: 0)
                delivered.append(ev)
            }
        }

        /// Runs one tick and lets the game consume what was posted.
        func tickAndPump() {
            queue.tick()
            pumpClient()
        }

        /// Drains every pending key press to the game.
        func drainAll() {
            pumpClient()
            while queue.hasKeyDown || queue.pendingCount > 0 {
                queue.tick()
                pumpClient()
            }
        }

        /// Replays all key-downs delivered to the game into the resulting edit-box string.
        func gameBox() -> String {
            var box = ""
            for e in delivered where e.isDown {
                guard let chars = e.chars else { continue }
                if e.code == SP_KB_RETURN_KEY { box += "\r" }
                else { box = sp_kb_after_key(box, e.code, chars) }
            }
            return box
        }
    }

    private func dispatch(_ text: String?, prepare: (() -> UInt)? = nil) -> (Bool, [KeyPress]) {
        var emitted: [KeyPress] = []
        let ok = sp_kb_paste_dispatch(text, prepare) { code, ch in
            emitted.append(KeyPress(code: code, chars: ch))
        }
        return (ok, emitted)
    }

    private func sanitizeUTF16(_ units: [unichar], inTruncated: Bool = false, outCap: Int = Int(SP_KB_PASTE_MAX_UNITS)) -> ([unichar], Bool) {
        var out = Array(repeating: unichar(0xFFFF), count: outCap)
        var maySplit = false
        var stoppedCp: UInt32 = 0
        let n = units.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                sp_kb_sanitize_utf16(src.baseAddress, src.count, inTruncated, dst.baseAddress, dst.count, &maySplit, &stoppedCp)
            }
        }
        return (Array(out.prefix(n)), maySplit)
    }

    // ---- key mapping & printable ASCII

    func testAllPrintableASCIIMapsToUSKeyCodesAndNeverSpecialKeys() {
        // Leading/trailing ASCII space is trimmed by paste sanitization, so test 0x21..0x7E plus an internal space.
        let nonSpace = String((0x21...0x7E).compactMap { UnicodeScalar($0).map(Character.init) })
        let input = "a " + nonSpace
        let (ok, keys) = dispatch(input)
        XCTAssertTrue(ok)
        XCTAssertEqual(keys.map(\.chars).joined(), input)

        // Special/editing Mac key codes that pasted text must never emit: Return, Keypad Enter, Tab,
        // Backspace, Escape, Forward Delete, and arrows.
        let forbiddenCodes: Set<UInt16> = [0x24, 0x4C, 0x30, 0x33, 0x35, 0x75, 0x7B, 0x7C, 0x7D, 0x7E]
        for key in keys {
            XCTAssertNotEqual(key.code, SP_KB_NO_KEY, "printable ASCII \(key.chars.debugDescription) should have a US key code")
            XCTAssertFalse(forbiddenCodes.contains(key.code), "printable ASCII \(key.chars.debugDescription) mapped to special key 0x\(String(key.code, radix: 16))")
        }

        // Plain and shifted counterparts share the same Mac key code (no Shift flag sent).
        XCTAssertEqual(sp_kb_code("a"), sp_kb_code("A"))
        XCTAssertEqual(sp_kb_code("1"), sp_kb_code("!"))
        XCTAssertEqual(sp_kb_code("`"), sp_kb_code("~"))
        XCTAssertEqual(sp_kb_code(" "), 0x31)
    }

    func testComplexSymbolsPreservedVerbatim() {
        let text = "Tr0ub4dor&3! `~-_=+[]\\{}|;':\",./<>?"
        let (ok, keys) = dispatch(text)
        XCTAssertTrue(ok)
        XCTAssertEqual(keys.map(\.chars).joined(), text)
    }

    // ---- newline, tab, space, and control-character sanitization

    func testNewlinesTabsAndSurroundingSpacesSanitizedSafely() {
        let cases: [(String, String)] = [
            ("123456\n", "123456"),
            (" 123456 \r\n", "123456"),
            ("\u{00A0}123456\u{00A0}", "123456"),
            ("  hello\nworld  ", "hello world"),
            ("hello\r\n\r\nworld", "hello world"),
            ("hello \nworld", "hello world"),
            ("hello\n world", "hello world"),
            ("hello \n world", "hello world"),
            ("a\tb\u{000B}c\u{000C}d\u{0085}e\u{2028}f\u{2029}g", "a b c d e f g"),
            ("123 456", "123 456"),
        ]
        for (input, expected) in cases {
            let (ok, keys) = dispatch(input)
            XCTAssertTrue(ok, "expected output for \(input.debugDescription)")
            XCTAssertEqual(keys.map(\.chars).joined(), expected, "input \(input.debugDescription)")
            for key in keys {
                XCTAssertNotEqual(key.code, SP_KB_RETURN_KEY, "must never emit Return")
                XCTAssertNotEqual(key.code, 0x30, "must never emit Tab")
            }
        }
    }

    func testControlCharsBidiBOMFunctionPUAAndUnpairedSurrogatesDropped() {
        let raw: [unichar] = [
            0xFEFF,                  // BOM
            0x0000, 0x0007,          // NUL, BEL
            0x0008, 0x001B,          // BS, ESC
            0x00AD, 0x061C,          // SHY, Arabic Letter Mark (ALM)
            0x200B, 0x200C, 0x200E,  // ZWSP, ZWNJ, LRM
            0x202A, 0x202E,          // bidi overrides
            0x2060, 0x2066, 0xFFF9,  // word joiner, bidi isolate, interlinear annotation anchor
            0x0061,                  // 'a'
            0x007F, 0x0080, 0x009F,  // DEL, C1
            0xF700, 0xF728, 0xF8FF,  // AppKit function-key PUA
            0xFDD0, 0xFDEF, 0xFFFE, 0xFFFF,  // noncharacters
            0xD83D,                  // unpaired high surrogate before ASCII
            0x0062,                  // 'b'
            0xDE00,                  // unpaired low surrogate
            0xD83D, 0xDE00,          // valid surrogate pair: U+1F600
            0xFF11,                  // fullwidth digit '１' (must pass through)
            0x0063,                  // 'c'
            0xD83D,                  // trailing unpaired high surrogate
        ]
        let (clean, maySplit) = sanitizeUTF16(raw)
        XCTAssertFalse(maySplit)
        XCTAssertEqual(String(utf16CodeUnits: clean, count: clean.count), "ab😀１c")
    }

    func testFunctionKeyPUARangeAllowsFullwidthDigitsAndCJKCompatibility() {
        XCTAssertTrue(sp_kb_is_function_key_char(0xF700))
        XCTAssertTrue(sp_kb_is_function_key_char(0xF728))
        XCTAssertTrue(sp_kb_is_function_key_char(0xF8FF))
        XCTAssertFalse(sp_kb_is_function_key_char(0xF6FF))
        XCTAssertFalse(sp_kb_is_function_key_char(0xF900))  // CJK Compatibility Ideograph
        XCTAssertFalse(sp_kb_is_function_key_char(0xFF11))  // Fullwidth digit '１'

        let (ok, keys) = dispatch("１２３")
        XCTAssertTrue(ok)
        XCTAssertEqual(keys.map(\.chars), ["１", "２", "３"])
        for key in keys {
            XCTAssertEqual(key.code, SP_KB_NO_KEY)
            XCTAssertFalse(sp_kb_is_function_key_char((key.chars as NSString).character(at: 0)))
        }
    }

    func testEmptyWhitespaceAndControlOnlyNeverInvokePrepareOrEmit() {
        let inputs: [String?] = [
            nil,
            "",
            "   ",
            "\u{00A0} \u{00A0}",
            "\n\r\t\u{0085}\u{2028}\u{2029}",
            "\u{0000}\u{0008}\u{001B}\u{007F}\u{0080}\u{F700}\u{FEFF}\u{200B}\u{202E}",
        ]
        for input in inputs {
            var prepared = false
            let (ok, keys) = dispatch(input) {
                prepared = true
                return UInt(SP_KB_PASTE_MAX_CHARS)
            }
            XCTAssertFalse(ok)
            XCTAssertFalse(prepared, "prepare must not run when sanitized text is empty")
            XCTAssertTrue(keys.isEmpty)
        }
    }

    func testSanitizeCapacityNeverLeavesDanglingSpaceOrSplitSurrogate() {
        let multiline = Array("hello\nworld".utf16)
        let (cappedSpace, split1) = sanitizeUTF16(multiline, outCap: 6)
        XCTAssertFalse(split1, "newline separated 'hello' cleanly before truncation")
        XCTAssertEqual(String(utf16CodeUnits: cappedSpace, count: cappedSpace.count), "hello")

        let emoji = Array("hello😀".utf16)
        let (cappedSurrogate, split2) = sanitizeUTF16(emoji, outCap: 6)
        XCTAssertTrue(split2, "truncation cut right after non-whitespace 'o'")
        XCTAssertEqual(String(utf16CodeUnits: cappedSurrogate, count: cappedSurrogate.count), "hello")

        let (fitsSurrogate, split3) = sanitizeUTF16(emoji, outCap: 7)
        XCTAssertFalse(split3)
        XCTAssertEqual(String(utf16CodeUnits: fitsSurrogate, count: fitsSurrogate.count), "hello😀")
    }

    func testUTF16CapDropsIncompleteClusterAndPreservesCompleteClusterAtSeparatorBoundary() {
        let family = "👨‍👩‍👧‍👦"
        XCTAssertEqual((family as NSString).length, 11)

        // 4 ASCII + 92 complete family emojis (1016 units) leaves 8 units for the 93rd, cutting mid-ZWJ.
        let familyOverflow = "aaaa" + String(repeating: family, count: 95)
        let (ok1, keys1) = dispatch(familyOverflow)
        XCTAssertTrue(ok1)
        XCTAssertEqual(keys1.count, 4 + 92)
        XCTAssertEqual(keys1.prefix(4).map(\.chars).joined(), "aaaa")
        XCTAssertTrue(keys1.dropFirst(4).allSatisfy { $0.chars == family },
                      "truncating mid-ZWJ must drop the partial final cluster")

        // 93 complete family emojis (1023 units) followed by "\nX", " X", or a 94th adjacent family emoji:
        // lookahead proves #93 is complete and must not be dropped even when #94's first surrogate pair overflows 1024.
        for suffix in ["\nX", " X", family] {
            let exactBoundary = String(repeating: family, count: 93) + suffix
            let (ok, keys) = dispatch(exactBoundary)
            XCTAssertTrue(ok)
            XCTAssertEqual(keys.count, 93, "complete 93rd cluster before \(suffix.debugDescription) must be preserved")
            XCTAssertTrue(keys.allSatisfy { $0.chars == family })
        }

        // UAX #29 GB9b Prepend scalars (e.g. U+0600 ARABIC NUMBER SIGN) at unit 1024 followed by a digit
        // or space must not be emitted as an orphaned fragment when their base scalar overflows 1024.
        for suffix in ["\u{0600}\u{0661}", "\u{0600} X"] {
            let prependCut = String(repeating: family, count: 93) + suffix
            let (okPrepend, keysPrepend) = dispatch(prependCut)
            XCTAssertTrue(okPrepend)
            XCTAssertEqual(keysPrepend.count, 93, "stranded Prepend before \(suffix.debugDescription) must be dropped")
            XCTAssertTrue(keysPrepend.allSatisfy { $0.chars == family })
        }
        // Without truncation, a Prepend sequence passes through intact.
        let (okIntactPrepend, keysIntactPrepend) = dispatch("\u{0600}\u{0661}")
        XCTAssertTrue(okIntactPrepend)
        XCTAssertEqual(keysIntactPrepend.map(\.chars).joined(), "\u{0600}\u{0661}")

        // 2 ASCII + 93 adjacent family emojis (1025 units) cuts the 93rd right before its final 👦 scalar;
        // lookahead sees 👦 extends the trailing cluster and drops the incomplete 93rd.
        let cutBeforeLastMember = "aa" + String(repeating: family, count: 93)
        let (okCut, keysCut) = dispatch(cutBeforeLastMember)
        XCTAssertTrue(okCut)
        XCTAssertEqual(keysCut.count, 2 + 92)
        XCTAssertEqual(keysCut.prefix(2).map(\.chars).joined(), "aa")
        XCTAssertTrue(keysCut.dropFirst(2).allSatisfy { $0.chars == family })

        // Regional-indicator flags (4 UTF-16 units each): 257 adjacent flags preserves all 256 complete flags;
        // "a" + 256 flags cuts flag #256 between its two RI scalars and drops the half-flag.
        let flag = "🇺🇸"
        XCTAssertEqual((flag as NSString).length, 4)
        let (okFlags, keysFlags) = dispatch(String(repeating: flag, count: 257))
        XCTAssertTrue(okFlags)
        XCTAssertEqual(keysFlags.count, 256)
        XCTAssertTrue(keysFlags.allSatisfy { $0.chars == flag })

        let (okHalfFlag, keysHalfFlag) = dispatch("a" + String(repeating: flag, count: 256))
        XCTAssertTrue(okHalfFlag)
        XCTAssertEqual(keysHalfFlag.count, 1 + 255)
        XCTAssertEqual(keysHalfFlag.first?.chars, "a")
        XCTAssertTrue(keysHalfFlag.dropFirst().allSatisfy { $0.chars == flag })

        // 1 ASCII + 255 skin-toned emojis (1021 units) leaves 3 units for #256, cutting off the skin tone.
        let thumbsUp = "👍🏽"
        XCTAssertEqual((thumbsUp as NSString).length, 4)
        let skinToneOverflow = "a" + String(repeating: thumbsUp, count: 260)
        let (ok2, keys2) = dispatch(skinToneOverflow)
        XCTAssertTrue(ok2)
        XCTAssertEqual(keys2.count, 1 + 255)
        XCTAssertEqual(keys2.first?.chars, "a")
        XCTAssertTrue(keys2.dropFirst().allSatisfy { $0.chars == thumbsUp },
                      "truncating at SP_KB_PASTE_MAX_UNITS must not strip skin-tone modifier")

        // Long whitespace run past SP_KB_PASTE_MAX_UNITS followed by non-whitespace past SP_KB_PASTE_MAX_SCAN:
        // sanitization stops inside the spaces and trims cleanly to "hello" without chopping 'o'.
        let spacesThenJunk = "hello" + String(repeating: " ", count: Int(SP_KB_PASTE_MAX_UNITS) + 10)
            + String(repeating: "x", count: Int(SP_KB_PASTE_MAX_SCAN))
        let (ok3, keys3) = dispatch(spacesThenJunk)
        XCTAssertTrue(ok3)
        XCTAssertEqual(keys3.map(\.chars).joined(), "hello")
    }

    // ---- Unicode, length caps, queue budget, and zeroing

    func testUnicodeComposedCharactersMapToNoKeyAndSurviveBufferZeroing() {
        let input = "café 日本語 👍🏽 👨‍👩‍👧‍👦 🏳️‍🌈"
        let (ok, keys) = dispatch(input)
        XCTAssertTrue(ok)
        XCTAssertEqual(keys.map(\.chars), ["c", "a", "f", "é", " ", "日", "本", "語", " ", "👍🏽", " ", "👨‍👩‍👧‍👦", " ", "🏳️‍🌈"])
        XCTAssertEqual(keys[0].code, sp_kb_code("c"))
        XCTAssertEqual(keys[3].code, SP_KB_NO_KEY)
        XCTAssertEqual(keys[5].code, SP_KB_NO_KEY)
        XCTAssertEqual(keys[9].code, SP_KB_NO_KEY)
        XCTAssertEqual(keys[11].code, SP_KB_NO_KEY)
        XCTAssertEqual(keys[13].code, SP_KB_NO_KEY)
    }

    func testLengthCapsAndQueueBudget() {
        let longASCII = String(repeating: "a", count: Int(SP_KB_PASTE_MAX_CHARS) + 80)
        let (ok1, keys1) = dispatch(longASCII)
        XCTAssertTrue(ok1)
        XCTAssertEqual(keys1.count, Int(SP_KB_PASTE_MAX_CHARS))

        // 255 ASCII characters followed by a surrogate-pair emoji stays whole as character #256.
        let boundaryEmoji = String(repeating: "x", count: Int(SP_KB_PASTE_MAX_CHARS) - 1) + "😀tail"
        let (ok2, keys2) = dispatch(boundaryEmoji)
        XCTAssertTrue(ok2)
        XCTAssertEqual(keys2.count, Int(SP_KB_PASTE_MAX_CHARS))
        XCTAssertEqual(keys2.last, KeyPress(code: SP_KB_NO_KEY, chars: "😀"))

        // Leading newlines within scan window are skipped; beyond SP_KB_PASTE_MAX_SCAN scan stops safely.
        let paddedCode = String(repeating: "\n", count: 100) + "123456"
        let (ok3, keys3) = dispatch(paddedCode)
        XCTAssertTrue(ok3)
        XCTAssertEqual(keys3.map(\.chars).joined(), "123456")

        let pathological = String(repeating: "\n", count: Int(SP_KB_PASTE_MAX_SCAN) + 50) + "123456"
        let (ok4, keys4) = dispatch(pathological)
        XCTAssertFalse(ok4)
        XCTAssertTrue(keys4.isEmpty)

        // Trailing whitespace past SP_KB_PASTE_MAX_SCAN must not chop off the real text before it.
        let trailingSpaces = "hello" + String(repeating: " ", count: Int(SP_KB_PASTE_MAX_SCAN) + 50)
        let (ok5, keys5) = dispatch(trailingSpaces)
        XCTAssertTrue(ok5)
        XCTAssertEqual(keys5.map(\.chars).joined(), "hello")

        // Queue room budgeting and prepare cancellation/capping/clamping.
        XCTAssertEqual(sp_kb_paste_room(0), UInt(SP_KB_PASTE_MAX_CHARS))
        XCTAssertEqual(sp_kb_paste_room(UInt(SP_KB_PASTE_MAX_CHARS)), UInt(SP_KB_PASTE_MAX_CHARS))
        XCTAssertEqual(sp_kb_paste_room(UInt(SP_KB_PASTE_MAX_QUEUE) - 12), 12)
        XCTAssertEqual(sp_kb_paste_room(UInt(SP_KB_PASTE_MAX_QUEUE)), 0)
        XCTAssertEqual(sp_kb_paste_room(UInt(SP_KB_PASTE_MAX_QUEUE) + 50), 0)

        let (cancelled, cancelledKeys) = dispatch("123456") { 0 }
        XCTAssertFalse(cancelled)
        XCTAssertTrue(cancelledKeys.isEmpty)

        let (capped, cappedKeys) = dispatch("1234567890") { 4 }
        XCTAssertTrue(capped)
        XCTAssertEqual(cappedKeys.map(\.chars).joined(), "1234")

        // prepare returning > SP_KB_PASTE_MAX_CHARS is clamped to SP_KB_PASTE_MAX_CHARS.
        let (clamped, clampedKeys) = dispatch(longASCII) { 1000 }
        XCTAssertTrue(clamped)
        XCTAssertEqual(clampedKeys.count, Int(SP_KB_PASTE_MAX_CHARS))
    }

    func testTransientBufferZeroingClearsEveryCodeUnit() {
        var buf = Array("FAKE-SECRET-P@ssw0rd!".utf16)
        buf.withUnsafeMutableBufferPointer { sp_kb_zero_utf16($0.baseAddress, $0.count) }
        XCTAssertTrue(buf.allSatisfy { $0 == 0 })
    }

    // ---- real production SPKeyboardQueue & unread AppKit event pruning

    func testPostedMutableEventsStayDistinctAndImmutableAcrossDelayedDequeue() {
        let h = QueueHarness()
        XCTAssertTrue(h.queue.paste(isActive: { true }, readClipboard: { "ab" }, beforeDispatch: nil, log: nil))

        // Retain the unread mutable FakeSPEvent ('a' Down) without pumping the client yet.
        XCTAssertEqual(h.appKitEvents.count, 1)
        let firstDown = h.appKitEvents.object(at: 0) as! FakeSPEvent
        XCTAssertTrue(firstDown.isDown)
        XCTAssertEqual(firstDown.chars, "a")

        // Advance ticks while firstDown is still sitting unread in appKitEvents (simulating >30 ms frame hitch).
        h.queue.tick()
        h.queue.tick()
        XCTAssertFalse(h.queue.hasKeyDown)
        XCTAssertEqual(h.appKitEvents.count, 4)

        let firstUp = h.appKitEvents.object(at: 1) as! FakeSPEvent
        let secondDown = h.appKitEvents.object(at: 2) as! FakeSPEvent
        let secondUp = h.appKitEvents.object(at: 3) as! FakeSPEvent

        // Distinct instances, never mutated after posting.
        XCTAssertTrue(firstDown !== firstUp)
        XCTAssertTrue(secondDown !== secondUp)
        XCTAssertEqual(firstDown.chars, "a")
        XCTAssertEqual(firstDown.code, sp_kb_code("a"))
        XCTAssertEqual(firstUp.isDown, false)
        XCTAssertEqual(firstUp.chars, "a")
        XCTAssertEqual(secondDown.isDown, true)
        XCTAssertEqual(secondDown.chars, "b")
        XCTAssertEqual(secondUp.isDown, false)
        XCTAssertEqual(secondUp.chars, "b")

        h.pumpClient()
        XCTAssertEqual(h.gameBox(), "ab")
    }

    func testProductionQueueTypingPasteBackspaceAndAutocorrectSync() {
        let h = QueueHarness()
        var buffer = ""

        func syncBuf() { h.queue.syncLine(buffer) }
        func backspace() {
            if buffer.isEmpty {
                h.queue.pressBackspaceSynced(false)
                return
            }
            let ns = buffer as NSString
            let r = ns.rangeOfComposedCharacterSequence(at: ns.length - 1)
            buffer = ns.replacingCharacters(in: r, with: "")
            syncBuf()
        }

        // Type "ab" ('a' goes down immediately, 'b' sits revocable in pending), then paste a code.
        buffer = "ab"
        syncBuf()
        XCTAssertEqual(h.queue.revocableCount, 1)
        XCTAssertEqual(h.queue.sent, "a")

        XCTAssertTrue(h.queue.paste(isActive: { true }, readClipboard: { " 123456\n" }, beforeDispatch: {
            syncBuf()
            h.queue.forgetSent()
            buffer = ""
        }, log: nil))
        XCTAssertEqual(h.queue.revocableCount, 0)
        XCTAssertEqual(h.queue.sent, "")
        XCTAssertEqual(buffer, "")

        // Backspace right after pasting (while pasted keys are still draining) appends behind '6'.
        backspace()
        h.tickAndPump()
        h.tickAndPump()

        // Type "xy", then autocorrect revises it to "xz" (must never touch pasted "12345").
        buffer = "xy"
        syncBuf()
        XCTAssertEqual(h.queue.revocableCount, 2)
        buffer = "xz"
        syncBuf()
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "ab12345xz")

        // Backspace 3 times: first 2 delete 'z' and 'x' via buffer sync, 3rd deletes pasted '5'.
        backspace()
        backspace()
        backspace()
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "ab1234")

        // Empty/control-only paste leaves active buffer untouched.
        buffer = "ok"
        syncBuf()
        XCTAssertFalse(h.queue.paste(isActive: { true }, readClipboard: { "  \n\t\u{001B} " }, beforeDispatch: {
            XCTFail("beforeDispatch must not run on empty sanitized paste")
        }, log: nil))
        XCTAssertEqual(buffer, "ok")
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "ab1234ok")

        // Pasted surrogate-pair emoji deletes cleanly with one Backspace.
        XCTAssertTrue(h.queue.paste(isActive: { true }, readClipboard: { "😀" }, beforeDispatch: {
            h.queue.forgetSent()
            buffer = ""
        }, log: nil))
        backspace()
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "ab1234ok")
    }

    func testTargetChangedDropsUnreadPasteEventsAndInvalidatesStaleTicks() throws {
        // Case 1: Paste '0' Down is STILL unread in appKitEvents (same UIKit turn before game pumps).
        let h1 = QueueHarness()
        XCTAssertTrue(h1.queue.paste(isActive: { true }, readClipboard: { "0123456789" }, beforeDispatch: nil, log: nil))
        XCTAssertEqual(h1.appKitEvents.count, 1)  // unread '0' Down
        let staleTickGen = try XCTUnwrap(h1.scheduledTickGens.last)

        // Focus cancels before game ever dequeues '0': unread '0' Down and '1'..'9' are all dropped!
        h1.queue.targetChanged()
        XCTAssertEqual(h1.appKitEvents.count, 0)
        XCTAssertEqual(h1.queue.pendingCount, 0)
        XCTAssertFalse(h1.queue.hasKeyDown)

        // User starts typing 'x' in the new box; firing the stale tick from cancelled '0' must NOT release 'x'.
        h1.queue.typeString("x")
        XCTAssertTrue(h1.queue.hasKeyDown)
        h1.queue.tickIfGeneration(staleTickGen)
        XCTAssertTrue(h1.queue.hasKeyDown, "stale tick from cancelled paste must be ignored")
        h1.drainAll()
        XCTAssertEqual(h1.gameBox(), "x")

        // Case 2: Game ALREADY dequeued '0' Down, then tick posted '0' Up + '1' Down (both unread in appKitEvents),
        // and '2'..'9' + post-paste Backspace + typing sit in queue.pending.
        let h2 = QueueHarness()
        XCTAssertTrue(h2.queue.paste(isActive: { true }, readClipboard: { "0123456789" }, beforeDispatch: nil, log: nil))
        h2.pumpClient()  // game now holds '0' Down!
        h2.queue.tick()  // posts '0' Up (seq 1) and '1' Down (seq 2) into appKitEvents, both unread
        h2.queue.pressBackspaceSynced(false)
        h2.queue.syncLine("xy")
        h2.queue.keep()  // folds 'xy' into sent so revocable == 0; targetChanged must still reset sent!
        XCTAssertEqual(h2.queue.revocableCount, 0)
        XCTAssertEqual(h2.queue.sent, "xy")

        // Target changes: '0' Up MUST remain (game saw '0' Down), '1' unread Down MUST be dropped,
        // '2'..'9'+BS+'x'+'y' MUST be dropped, _down ('1') cleared, and sent reset to "".
        h2.queue.targetChanged()
        XCTAssertEqual(h2.queue.pendingCount, 0)
        XCTAssertEqual(h2.queue.sent, "")
        XCTAssertFalse(h2.queue.hasKeyDown, "unread '1' Down was pruned so no orphan '1' Up should fire")
        XCTAssertEqual(h2.appKitEvents.count, 1)
        let survivingUp = h2.appKitEvents.object(at: 0) as! FakeSPEvent
        XCTAssertFalse(survivingUp.isDown)
        XCTAssertEqual(survivingUp.chars, "0")

        h2.drainAll()
        XCTAssertEqual(h2.gameBox(), "0")
        XCTAssertEqual(h2.delivered.count, 2)  // '0' Down + '0' Up, balanced!

        // Case 3: Last pasted key '9' was ALREADY delivered to game, and a post-paste Backspace is pending.
        let h3 = QueueHarness()
        XCTAssertTrue(h3.queue.paste(isActive: { true }, readClipboard: { "9" }, beforeDispatch: nil, log: nil))
        h3.pumpClient()  // game received '9' Down
        h3.queue.pressBackspaceSynced(false)
        h3.queue.targetChanged()
        XCTAssertEqual(h3.queue.pendingCount, 0, "trailing Backspace behind active paste must be dropped")
        XCTAssertTrue(h3.queue.hasKeyDown, "delivered '9' Down must keep its pending KeyUp")
        h3.drainAll()
        XCTAssertEqual(h3.delivered.count, 2)
        XCTAssertEqual(h3.delivered[0].isDown, true)
        XCTAssertEqual(h3.delivered[0].chars, "9")
        XCTAssertEqual(h3.delivered[1].isDown, false)
        XCTAssertEqual(h3.delivered[1].chars, "9")
        XCTAssertEqual(h3.gameBox(), "9")
    }

    func testProductionQueuePromptAbortRefusalLogsPendingReturnAndReentrancy() {
        let h = QueueHarness()
        let secret = "FAKE-SECRET-P@ssw0rd-987654\n"

        // 1. Pre-clipboard refusal when no box is active logs fixed content-free message and never reads clipboard.
        var readCalled = false
        var logs: [String] = []
        XCTAssertFalse(h.queue.paste(isActive: { false }, readClipboard: {
            readCalled = true
            return secret
        }, beforeDispatch: nil, log: { logs.append($0) }))
        XCTAssertFalse(readCalled)
        XCTAssertEqual(logs, ["Paste", "Paste: ignored (no active box)"])

        // 2. Keyboard closes while Allow Paste prompt runs.
        var active = true
        logs = []
        var dispatched = false
        XCTAssertFalse(h.queue.paste(isActive: { active }, readClipboard: {
            active = false
            return secret
        }, beforeDispatch: {
            dispatched = true
        }, log: { logs.append($0) }))
        XCTAssertFalse(dispatched)
        XCTAssertEqual(h.appKitEvents.count, 0)
        XCTAssertEqual(logs, ["Paste", "Paste: keyboard closed during the prompt"])
        XCTAssertFalse(logs.joined(separator: "\n").contains("FAKE-SECRET"))

        // 3. Target box changes while Allow Paste prompt runs.
        active = true
        logs = []
        XCTAssertFalse(h.queue.paste(isActive: { active }, readClipboard: {
            h.queue.targetChanged()
            return secret
        }, beforeDispatch: {
            dispatched = true
        }, log: { logs.append($0) }))
        XCTAssertFalse(dispatched)
        XCTAssertEqual(h.appKitEvents.count, 0)
        XCTAssertEqual(logs, ["Paste", "Paste: target changed during the prompt"])

        // 4. Re-entrant paste inside readClipboard is ignored.
        logs = []
        var reentrantOk = true
        XCTAssertTrue(h.queue.paste(isActive: { true }, readClipboard: {
            XCTAssertTrue(h.queue.isPasting)
            reentrantOk = h.queue.paste(isActive: { true }, readClipboard: { "should-not-run" }, beforeDispatch: nil, log: { logs.append($0) })
            return "123456"
        }, beforeDispatch: nil, log: { logs.append($0) }))
        XCTAssertFalse(h.queue.isPasting)
        XCTAssertFalse(reentrantOk)
        XCTAssertEqual(logs, ["Paste"])

        // Paste followed by Return drains all pasted digits, then Return.
        h.queue.pressReturn()
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "123456\r")

        // 5. A Return already pending in the queue refuses Paste with a fixed diagnostic log before reading clipboard.
        h.queue.typeString("hi")
        h.queue.pressReturn()
        XCTAssertTrue(h.queue.hasPendingReturn)
        readCalled = false
        logs = []
        XCTAssertFalse(h.queue.paste(isActive: { true }, readClipboard: {
            readCalled = true
            return "999999"
        }, beforeDispatch: nil, log: { logs.append($0) }))
        XCTAssertFalse(readCalled)
        XCTAssertEqual(logs, ["Paste", "Paste: ignored (Return pending)"])
        h.drainAll()
        XCTAssertEqual(h.gameBox(), "123456\rhi\r")

        // 6. Queue full refuses Paste before reading clipboard with a fixed diagnostic log.
        for _ in 0..<(Int(SP_KB_PASTE_MAX_QUEUE) + 1) {
            h.queue.pressKeyCode(sp_kb_code("a"), characters: "a", kind: .key)
        }
        readCalled = false
        logs = []
        XCTAssertFalse(h.queue.paste(isActive: { true }, readClipboard: {
            readCalled = true
            return "123"
        }, beforeDispatch: nil, log: { logs.append($0) }))
        XCTAssertFalse(readCalled)
        XCTAssertEqual(logs, ["Paste", "Paste: ignored (queue full)"])
        h.drainAll()

        // 7. A newline flushed by beforeDispatch (queued Return) cancels Paste before emitting.
        let h2 = QueueHarness()
        logs = []
        XCTAssertFalse(h2.queue.paste(isActive: { true }, readClipboard: { "777777" }, beforeDispatch: {
            h2.queue.pressReturn()
        }, log: { logs.append($0) }))
        XCTAssertEqual(logs, ["Paste"])
        h2.drainAll()
        XCTAssertEqual(h2.gameBox(), "\r")

        // 8. Explicit Done on the login screen (bumpTargetGen, then sp_forget = flush + forgetSent)
        // flushes any pending typed text behind the draining code and lets both finish draining in order.
        XCTAssertTrue(h2.queue.paste(isActive: { true }, readClipboard: { "654321" }, beforeDispatch: nil, log: nil))
        h2.queue.bumpTargetGen()
        h2.queue.syncLine("x")
        h2.queue.forgetSent()
        XCTAssertEqual(h2.queue.revocableCount, 0)
        XCTAssertEqual(h2.queue.sent, "")
        h2.drainAll()
        XCTAssertEqual(h2.gameBox(), "\r654321x")
    }

    func testDelayedDequeueReturnOrderingBothDirectionsAndFocusTransitions() throws {
        // Direction A (Return before Paste): Return's 30 ms tick already fired (_down == nil), but
        // Return Down and Return Up are still sitting unread in appKitEvents. Paste must wait until
        // the game actually dequeues Return (both Down and Up) before accepting clipboard input.
        let hA = QueueHarness()
        hA.queue.pressReturn()
        hA.queue.tick()  // Return Up posted; _down is now nil, both Return Down & Up unread in appKitEvents
        XCTAssertFalse(hA.queue.hasKeyDown)
        XCTAssertEqual(hA.queue.pendingCount, 0)
        XCTAssertTrue(hA.queue.hasPendingReturn, "unread Return in appKitEvents must still block Paste")

        var readCalled = false
        var logs: [String] = []
        XCTAssertFalse(hA.queue.paste(isActive: { true }, readClipboard: {
            readCalled = true
            return "123456"
        }, beforeDispatch: nil, log: { logs.append($0) }))
        XCTAssertFalse(readCalled)
        XCTAssertEqual(logs, ["Paste", "Paste: ignored (Return pending)"])

        // Even after the game dequeues Return Down, unread Return Up still keeps Paste waiting one frame.
        let retDown = hA.appKitEvents.object(at: 0) as! FakeSPEvent
        hA.appKitEvents.removeObject(at: 0)
        hA.delivered.append(retDown)
        XCTAssertTrue(hA.queue.hasPendingReturn)

        // Once Return Up is dequeued too, Paste proceeds cleanly.
        hA.pumpClient()
        XCTAssertFalse(hA.queue.hasPendingReturn)
        XCTAssertTrue(hA.queue.paste(isActive: { true }, readClipboard: { "123456" }, beforeDispatch: nil, log: nil))
        hA.drainAll()
        XCTAssertEqual(hA.gameBox(), "\r123456")

        // Direction B1 (Return and typing queued after Paste, already posted into appKitEvents unread):
        // targetChanged must remove BOTH the unread pasted keys AND the posted unread typing/Return so
        // Return can never be left behind to submit the wrong field.
        let hB1 = QueueHarness()
        XCTAssertTrue(hB1.queue.paste(isActive: { true }, readClipboard: { "ab" }, beforeDispatch: nil, log: nil))
        hB1.queue.syncLine("x")
        hB1.queue.pressReturn()
        // Advance ticks without pumping the game: 'a' Down/Up, 'b' Down/Up, 'x' Down/Up, Return Down are all unread.
        hB1.queue.tick()
        hB1.queue.tick()
        hB1.queue.tick()
        XCTAssertTrue(hB1.queue.hasKeyDown)
        XCTAssertEqual(hB1.appKitEvents.count, 7)
        let staleReturnTick = try XCTUnwrap(hB1.scheduledTickGens.last)

        hB1.queue.targetChanged()
        XCTAssertEqual(hB1.appKitEvents.count, 0, "unread paste, trailing typing, and trailing Return must all be pruned")
        XCTAssertFalse(hB1.queue.hasKeyDown)
        XCTAssertEqual(hB1.queue.pendingCount, 0)
        XCTAssertFalse(hB1.queue.hasPendingReturn)
        hB1.queue.tickIfGeneration(staleReturnTick)  // stale Return KeyUp tick must be ignored
        hB1.drainAll()
        XCTAssertEqual(hB1.gameBox(), "")
        XCTAssertEqual(hB1.delivered.count, 0)

        // Direction B2 (first paste char already dequeued, second paste char + Return still unread):
        // 'a' Up must survive so 'a' never sticks, while unread 'b' and Return are both dropped.
        let hB2 = QueueHarness()
        XCTAssertTrue(hB2.queue.paste(isActive: { true }, readClipboard: { "ab" }, beforeDispatch: nil, log: nil))
        hB2.pumpClient()  // game received 'a' Down
        hB2.queue.pressReturn()
        hB2.queue.tick()  // 'a' Up + 'b' Down unread
        hB2.queue.tick()  // 'b' Up + Return Down unread
        hB2.queue.targetChanged()
        hB2.drainAll()
        XCTAssertEqual(hB2.gameBox(), "a")
        XCTAssertEqual(hB2.delivered.count, 2)  // 'a' Down + 'a' Up only
        XCTAssertEqual(hB2.delivered[0].isDown, true)
        XCTAssertEqual(hB2.delivered[1].isDown, false)

        // Direction B3 (paste finished posting into appKitEvents so _down == nil, Return pressed while
        // paste Down is still unread in appKitEvents, then targetChanged): both paste and Return drop.
        let hB3 = QueueHarness()
        XCTAssertTrue(hB3.queue.paste(isActive: { true }, readClipboard: { "a" }, beforeDispatch: nil, log: nil))
        hB3.queue.tick()  // 'a' Up posted, _down == nil, 'a' Down + Up still unread
        XCTAssertFalse(hB3.queue.hasKeyDown)
        hB3.queue.pressReturn()  // queued behind unread paste in appKitEvents
        hB3.queue.targetChanged()
        hB3.drainAll()
        XCTAssertEqual(hB3.gameBox(), "")
        XCTAssertEqual(hB3.delivered.count, 0)

        // Unfocused focus-strip transitions (sp_kb_unfocused_should_cancel):
        // Login/character screen steady state never cancels manual keyboard or login paste.
        XCTAssertFalse(sp_kb_unfocused_should_cancel(false, false, false, false))
        XCTAssertFalse(sp_kb_unfocused_should_cancel(false, false, false, true))
        // Entering the world (strip appears: false -> true) with no focused box MUST cancel even after Done!
        XCTAssertTrue(sp_kb_unfocused_should_cancel(false, false, true, false))
        XCTAssertTrue(sp_kb_unfocused_should_cancel(false, false, true, true))
        // In-game focused box losing focus always cancels.
        XCTAssertTrue(sp_kb_unfocused_should_cancel(true, true, true, false))
        XCTAssertTrue(sp_kb_unfocused_should_cancel(true, true, true, true))
        // Strip disappearing (loading screen, hidden UI, logout: true -> false) always cancels.
        XCTAssertTrue(sp_kb_unfocused_should_cancel(false, true, false, false))
        XCTAssertTrue(sp_kb_unfocused_should_cancel(true, true, false, true))
        // In-game steady state with no focused box: only cancels if keyboard was somehow still up.
        XCTAssertFalse(sp_kb_unfocused_should_cancel(false, true, true, false))
        XCTAssertTrue(sp_kb_unfocused_should_cancel(false, true, true, true))
    }

    func testPastePauseResumeSurvivingDownUntaintedEmptyPendingSentResetAndDiscardSent() {
        // 1. Missing strip frame pauses paste delivery while still releasing the currently down key;
        // resuming drains the remaining characters seamlessly.
        let hPause = QueueHarness()
        XCTAssertTrue(hPause.queue.paste(isActive: { true }, readClipboard: { "abc" }, beforeDispatch: nil, log: nil))
        hPause.pumpClient()  // 'a' Down received by game
        hPause.queue.pastePaused = true
        hPause.tickAndPump()  // 'a' Up posts and releases cleanly, 'b' stays paused in pending
        XCTAssertFalse(hPause.queue.hasKeyDown)
        XCTAssertEqual(hPause.queue.pendingCount, 2)
        XCTAssertEqual(hPause.delivered.count, 2)  // 'a' Down + 'a' Up only
        hPause.tickAndPump()  // further ticks while paused post nothing
        XCTAssertEqual(hPause.delivered.count, 2)
        hPause.queue.pastePaused = false  // strip returns: immediately pops 'b' Down
        XCTAssertTrue(hPause.queue.hasKeyDown)
        hPause.drainAll()
        XCTAssertEqual(hPause.gameBox(), "abc")

        // 2. Pause followed by strip-gone cancellation (targetChanged) drops paused paste with zero leaks.
        let hCancel = QueueHarness()
        XCTAssertTrue(hCancel.queue.paste(isActive: { true }, readClipboard: { "abc" }, beforeDispatch: nil, log: nil))
        hCancel.pumpClient()  // 'a' Down received
        hCancel.queue.pastePaused = true
        hCancel.tickAndPump()  // 'a' Up released, 'b','c' paused
        hCancel.queue.targetChanged()
        hCancel.queue.pastePaused = false
        hCancel.drainAll()
        XCTAssertEqual(hCancel.gameBox(), "a")
        XCTAssertEqual(hCancel.delivered.count, 2)

        // 3. Surviving _down (already dequeued before targetChanged) emits its paired KeyUp without
        // tainting typing or Return queued for the next target during the remaining <=30 ms window.
        let hNext = QueueHarness()
        XCTAssertTrue(hNext.queue.paste(isActive: { true }, readClipboard: { "ab" }, beforeDispatch: nil, log: nil))
        hNext.pumpClient()  // game dequeued 'a' Down
        hNext.queue.targetChanged()  // keeps 'a' for its KeyUp (pasteSeq cleared), drops 'b'
        XCTAssertTrue(hNext.queue.hasKeyDown)
        XCTAssertEqual(hNext.queue.pendingCount, 0)
        // New target types "x" and presses Return before 'a' Up fires, then another targetChanged happens.
        hNext.queue.syncLine("x")
        hNext.queue.pressReturn()
        hNext.queue.targetChanged()  // must NOT drop untainted "x" or Return!
        hNext.drainAll()
        XCTAssertEqual(hNext.gameBox(), "ax\r")
        XCTAssertEqual(hNext.delivered.count, 6)  // 'a' D/U, 'x' D/U, Return D/U

        // 4. targetChanged resets _sent even when _pending is empty after dropping unread paste-tainted events.
        let hSent1 = QueueHarness()
        XCTAssertTrue(hSent1.queue.paste(isActive: { true }, readClipboard: { "a" }, beforeDispatch: nil, log: nil))
        hSent1.queue.tick()  // 'a' Down + Up unread in appKitEvents, _down == nil
        hSent1.queue.syncLine("x")  // 'x' gets pasteSeq != 0, pops into _down, folds into sent="x", pending empty
        XCTAssertEqual(hSent1.queue.pendingCount, 0)
        XCTAssertEqual(hSent1.queue.sent, "x")
        hSent1.queue.targetChanged()
        XCTAssertEqual(hSent1.queue.sent, "", "dropping unread paste-tainted _down must reset sent even with empty pending")
        XCTAssertEqual(hSent1.appKitEvents.count, 0)

        let hSent2 = QueueHarness()
        XCTAssertTrue(hSent2.queue.paste(isActive: { true }, readClipboard: { "a" }, beforeDispatch: nil, log: nil))
        hSent2.queue.tick()  // 'a' Down + Up unread, _down == nil
        hSent2.queue.syncLine("x")
        hSent2.queue.tick()  // 'x' Up posted too; _down == nil, _pending empty, 'a' and 'x' unread in appKitEvents
        XCTAssertFalse(hSent2.queue.hasKeyDown)
        XCTAssertEqual(hSent2.queue.pendingCount, 0)
        XCTAssertEqual(hSent2.queue.sent, "x")
        hSent2.queue.targetChanged()
        XCTAssertEqual(hSent2.queue.sent, "", "dropping unread paste-tainted events must reset sent even when _down and _pending are empty")
        XCTAssertEqual(hSent2.appKitEvents.count, 0)

        // 5. discardSent drops revocable pending typing and resets _sent (backgrounding / involuntary close).
        let hDiscard = QueueHarness()
        hDiscard.queue.syncLine("abc")
        XCTAssertEqual(hDiscard.queue.sent, "a")
        XCTAssertEqual(hDiscard.queue.revocableCount, 2)
        hDiscard.queue.discardSent()
        XCTAssertEqual(hDiscard.queue.pendingCount, 0)
        XCTAssertEqual(hDiscard.queue.revocableCount, 0)
        XCTAssertEqual(hDiscard.queue.sent, "")
        hDiscard.drainAll()
        XCTAssertEqual(hDiscard.gameBox(), "a")

        // 6. sp_kb_has_unread_return_event skips non-key events and recognizes Keypad Enter (0x4C),
        // and Return-pending refusal takes precedence over isActive() so in-game logs stay unambiguous.
        let hRet = QueueHarness()
        hRet.appKitEvents.add(FakeSPEvent(isDown: true, code: SP_KB_RETURN_KEY, chars: "", pasteSeq: 0, isKeyEvent: false))
        XCTAssertFalse(hRet.queue.hasPendingReturn, "non-key events with code 0x24 must be ignored")
        hRet.appKitEvents.add(FakeSPEvent(isDown: true, code: 0x4C, chars: "\r", pasteSeq: 0, isKeyEvent: true))
        XCTAssertTrue(hRet.queue.hasPendingReturn, "unread Keypad Enter (0x4C) key event must block Paste")
        var retLogs: [String] = []
        XCTAssertFalse(hRet.queue.paste(isActive: { false }, readClipboard: { "123" }, beforeDispatch: nil, log: { retLogs.append($0) }))
        XCTAssertEqual(retLogs, ["Paste", "Paste: ignored (Return pending)"])

        // 7. Same-box resize detection (sp_kb_is_same_box_resize) keeps multi-line paste alive when a box
        // wraps, while ruling out both Lua SetFocus changes AND native focus moves (where focusCalls stays
        // unchanged) to a different or stacked box.
        // Unchanged focusCalls + matching vertical-resize geometry (downward or upward wrap).
        XCTAssertTrue(sp_kb_is_same_box_resize(true, 5, 5, 100, 200, 230, 300, 100, 200, 260, 300))
        XCTAssertTrue(sp_kb_is_same_box_resize(true, 5, 5, 100, 200, 230, 300, 100, 170, 230, 300))
        // Unchanged non-zero focusCalls MUST still fail when geometry points to a different box (native click
        // or autoFocus popup), a vertically stacked same-width field (e.g. Mail To -> Subject), or a
        // center-anchored resize where both top and bottom move.
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 5, 5, 100, 200, 230, 300, 400, 50, 80, 150))
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 5, 5, 100, 200, 230, 300, 100, 240, 270, 300))
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 5, 5, 100, 200, 230, 300, 100, 185, 245, 300))
        // Changed focusCalls: new SetFocus (different box or explicit re-focus of same box, including 255 -> 0).
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 5, 6, 100, 200, 230, 300, 100, 200, 230, 300))
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 255, 0, 100, 200, 230, 300, 100, 200, 230, 300))
        // No previous focused box: never a resize.
        XCTAssertFalse(sp_kb_is_same_box_resize(false, -1, 5, 0, 0, 0, 0, 100, 200, 230, 300))
        // Fallback when SetFocus hook isn't active (0 -> 0) or counter is unavailable (-1): geometry alone decides.
        XCTAssertTrue(sp_kb_is_same_box_resize(true, 0, 0, 100, 200, 230, 300, 100.5, 200, 260, 300))
        XCTAssertTrue(sp_kb_is_same_box_resize(true, 0, 0, 100, 200, 230, 300, 100, 170, 230.5, 300))
        XCTAssertFalse(sp_kb_is_same_box_resize(true, 0, 0, 100, 200, 230, 300, 400, 50, 80, 150))
        XCTAssertTrue(sp_kb_is_same_box_resize(true, -1, 5, 100, 200, 230, 300, 100, 200, 260, 300))
        XCTAssertFalse(sp_kb_is_same_box_resize(true, -1, 5, 100, 200, 230, 300, 400, 50, 80, 150))
    }

    // ---- zero-secret logging & on-demand clipboard invariants

    func testZeroSecretLoggingThroughInjectedLogCallback() {
        let secret = "FAKE-SECRET-P@ssw0rd-987654\n"
        let inputs: [String?] = [secret, nil, "", "   \n\t", "123456"]
        for input in inputs {
            let h = QueueHarness()
            var logs: [String] = []
            _ = h.queue.paste(isActive: { true }, readClipboard: { input }, beforeDispatch: nil, log: { logs.append($0) })
            // Identical log regardless of content, length, emptiness, or denial.
            XCTAssertEqual(logs, ["Paste"])
            for line in logs {
                XCTAssertFalse(line.contains("FAKE-SECRET"))
                XCTAssertFalse(line.contains("987654"))
                XCTAssertFalse(line.contains("123456"))
                XCTAssertFalse(line.contains(String(secret.count)))
            }
        }
    }

    /// Extracts a balanced `{ ... }` method body starting at `signature` without relying on adjacent method order.
    private func extractMethodBody(signature: String, in source: String) -> String? {
        guard let start = source.range(of: signature),
              let openBrace = source.range(of: "{", range: start.upperBound..<source.endIndex) else { return nil }
        var depth = 0
        var idx = openBrace.lowerBound
        while idx < source.endIndex {
            let ch = source[idx]
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[start.lowerBound...idx])
                }
            }
            idx = source.index(after: idx)
        }
        return nil
    }

    func testSourceLevelPrivacyQuietDispatchAndPlatformGuards() throws {
        let repo = ClientAssemblyTests.repo
        let header = try String(contentsOf: repo.appending(path: "shims/appkit/spkeyboardpaste.h"), encoding: .utf8)
        let helper = try String(contentsOf: repo.appending(path: "shims/appkit/spkeyboardpaste.m"), encoding: .utf8)
        let impl = try String(contentsOf: repo.appending(path: "shims/appkit/spkeyboard.m"), encoding: .utf8)
        let eventImpl = try String(contentsOf: repo.appending(path: "shims/appkit/spevent.m"), encoding: .utf8)
        let hoverImpl = try String(contentsOf: repo.appending(path: "shims/appkit/sphover.m"), encoding: .utf8)

        func stripLineComments(_ s: String) -> String {
            s.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }

        // Neither spkeyboardpaste.h nor spkeyboardpaste.m calls any logger directly.
        for file in [("spkeyboardpaste.h", header), ("spkeyboardpaste.m", helper)] {
            let code = stripLineComments(file.1)
            for forbidden in ["os_log(", "fprintf(", "NSLog(", "sp_keyboard_say(", "sp_stub_log("] {
                XCTAssertFalse(code.contains(forbidden), "\(file.0) must never log directly (\(forbidden))")
            }
        }

        // spkeyboard.m stays guarded out of visionOS, keeps helpers static (no dylib export leak),
        // and posts exclusively through unlogged sp_post_quiet(.
        XCTAssertTrue(impl.contains("#if !TARGET_OS_VISION"), "spkeyboard.m must guard iOS-only keyboard code")
        let implCode = stripLineComments(impl)
        XCTAssertTrue(implCode.contains("#define SP_KB_LINKAGE static"),
                      "spkeyboard.m must keep spkeyboardpaste.m C helpers static inside libspAppKit.dylib")
        XCTAssertFalse(implCode.contains("sp_post("), "spkeyboard.m must always use unlogged sp_post_quiet(")
        XCTAssertTrue(implCode.contains("sp_post_quiet("))

        // UIPasteboard is only touched inside - (void)sp_paste (never passively polled elsewhere).
        let pasteMethod = try XCTUnwrap(extractMethodBody(signature: "- (void)sp_paste", in: impl),
                                        "missing - (void)sp_paste in spkeyboard.m")
        let pasteBody = stripLineComments(pasteMethod)
        let outsidePaste = stripLineComments(impl.replacingOccurrences(of: pasteMethod, with: ""))
        XCTAssertFalse(outsidePaste.contains("UIPasteboard"),
                       "spkeyboard.m must never passively read or poll UIPasteboard outside sp_paste")
        XCTAssertTrue(pasteBody.contains("UIPasteboard.generalPasteboard"))
        for forbidden in ["sp_stub_log(", "os_log(", "fprintf(", "NSLog("] {
            XCTAssertFalse(pasteBody.contains(forbidden), "sp_paste must not call \(forbidden)")
        }

        // sp_kb_queue() creates a fresh SPEvent on every Down/Up delivery (never mutates a reused SPEvent)
        // and spkeyboard.m cancels on DidEnterBackground rather than WillResignActive (avoiding self-cancelling
        // iOS's Allow Paste alert if WillResignActive fires around a synchronous clipboard read).
        let queueFunc = try XCTUnwrap(extractMethodBody(signature: "static SPKeyboardQueue *sp_kb_queue(void)", in: impl),
                                      "missing sp_kb_queue in spkeyboard.m")
        let queueBody = stripLineComments(queueFunc)
        XCTAssertTrue(queueBody.contains("SPEvent *e = sp_event(isDown ? SPKeyDown : SPKeyUp);"),
                      "sp_kb_queue postEvent callback must construct a fresh SPEvent per Down/Up delivery")
        XCTAssertFalse(implCode.contains("UIApplicationWillResignActiveNotification"),
                       "spkeyboard.m must not cancel paste on WillResignActive")
        XCTAssertTrue(implCode.contains("UIApplicationDidEnterBackgroundNotification"),
                      "spkeyboard.m must cancel paste on DidEnterBackground")
        XCTAssertTrue(queueBody.contains("sp_keyboard_cancel_without_flushing();"),
                      "sp_kb_queue 30 ms timer must clear hidden buffer without flushing on backgrounding")
        let openFunc = try XCTUnwrap(extractMethodBody(signature: "static void sp_keyboard_open(CGRect target)", in: impl),
                                     "missing sp_keyboard_open in spkeyboard.m")
        XCTAssertTrue(stripLineComments(openFunc).contains("sp_keyboard_cancel_without_flushing();"),
                      "sp_keyboard_open DidEnterBackground observer must clear hidden buffer without flushing")
        let focusFunc = try XCTUnwrap(extractMethodBody(signature: "static void sp_keyboard_focus(BOOL known, CGRect box, int focusCalls)", in: impl),
                                      "missing sp_keyboard_focus in spkeyboard.m")
        XCTAssertTrue(stripLineComments(focusFunc).contains("sp_keyboard_cancel_without_flushing();"),
                      "sp_keyboard_focus hardware-keyboard/launcher preemption path must clear hidden buffer without flushing")
        let hoverCode = stripLineComments(hoverImpl)
        XCTAssertTrue(hoverCode.contains("sp_keyboard_strip_frame(NO);"),
                      "sphover.m must pause in-game paste on the first missing strip frame")
        XCTAssertTrue(hoverCode.contains("sp_keyboard_strip_frame(YES);"),
                      "sphover.m must resume in-game paste on a valid strip frame")
        XCTAssertTrue(hoverCode.contains("sp_hover_focus_asm.data[8]"),
                      "sphover.m must read SPKeyboard.lua's trailing SetFocus counter at message byte 8")

        // spevent.m's function-key check is bounded to AppKit's 0xF700..0xF8FF PUA (not unbounded >= 0xF700).
        let eventCode = stripLineComments(eventImpl)
        XCTAssertNotNil(eventCode.firstMatch(of: /0xF700[^\n]*0xF8FF/),
                        "spevent.m must bound function-key PUA check to 0xF700..0xF8FF")
    }
}
