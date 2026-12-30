import GlassActSession
import Testing
#if os(macOS)
import AppKit
import CoreGraphics
#endif

@Suite("Synthetic Unicode keyCode 0 detection")
struct SyntheticUnicodeKeyTests {
    @Test("Physical keyCode 0 presses stay on the key path across modifiers, repeats, dead keys, and layouts")
    func physicalKeyZeroIgnored() {
        // Plain 'a' on US QWERTY
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [],
            cgUnicode: "a", characters: "a", charactersIgnoringModifiers: "a",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)

        // Held physical 'a' key repeat
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: true, modifiers: [],
            cgUnicode: "h", characters: "h", charactersIgnoringModifiers: "h",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)

        // Shift+a -> 'A' (Quartz cgUnicode is "a", AppKit characters is "A")
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [.shift],
            cgUnicode: "a", characters: "A", charactersIgnoringModifiers: "A",
            expectedKeyZero: "A", expectedUnshiftedKeyZero: "a"
        ) == nil)

        // CapsLock+a -> 'A'
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [.capsLock],
            cgUnicode: "a", characters: "A", charactersIgnoringModifiers: "A",
            expectedKeyZero: "A", expectedUnshiftedKeyZero: "a"
        ) == nil)

        // Shortcuts and Option-composed characters: Cmd+A, Ctrl+A, Option+A (å)
        for mod: SyntheticUnicodeKey.Modifiers in [[.command], [.control], [.option], [.command, .shift]] {
            #expect(SyntheticUnicodeKey.extract(
                keyCode: 0, isRepeat: false, modifiers: mod,
                cgUnicode: "h", characters: "å", charactersIgnoringModifiers: "a",
                expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
            ) == nil)
        }

        // Dead-key completion: Option+E followed by physical 'a' -> composed "á"
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [],
            cgUnicode: nil, characters: "á", charactersIgnoringModifiers: "a",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)

        // Non-US layouts (e.g. French AZERTY 'q', Russian 'ф')
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [],
            cgUnicode: "q", characters: "q", charactersIgnoringModifiers: "q",
            expectedKeyZero: "q", expectedUnshiftedKeyZero: "q"
        ) == nil)

        // Non-zero keyCodes are never intercepted
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 4, isRepeat: false, modifiers: [],
            cgUnicode: "h", characters: "h", charactersIgnoringModifiers: "h",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)
    }

    @Test("Synthetic Unicode payloads with keyCode 0 are extracted accurately")
    func syntheticUnicodeExtracted() {
        // Single non-'a' ASCII, uppercase 'A' without Shift/CapsLock, symbols, whitespace, CJK, emoji, multi-char
        let samples = ["h", "A", "!", " ", "\n", "\t", "é", "中文", "😀", "Hello, world!"]
        for sample in samples {
            #expect(SyntheticUnicodeKey.extract(
                keyCode: 0, isRepeat: false, modifiers: [],
                cgUnicode: sample, characters: sample, charactersIgnoringModifiers: sample,
                expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
            ) == sample)
        }

        // Synthetic non-A character even if Shift happens to be set
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [.shift],
            cgUnicode: "H", characters: "H", charactersIgnoringModifiers: "H",
            expectedKeyZero: "A", expectedUnshiftedKeyZero: "a"
        ) == "H")

        // Non-typable control chars and macOS function-key private-use sentinels are rejected
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [],
            cgUnicode: "\u{001B}", characters: "\u{001B}", charactersIgnoringModifiers: "\u{001B}",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)
        #expect(SyntheticUnicodeKey.extract(
            keyCode: 0, isRepeat: false, modifiers: [],
            cgUnicode: "\u{F700}", characters: "\u{F700}", charactersIgnoringModifiers: "\u{F700}",
            expectedKeyZero: "a", expectedUnshiftedKeyZero: "a"
        ) == nil)
    }

    @Test("SyntheticKeyZeroTracker suppresses matching keyUps without leaving physical 'a' stuck")
    func trackerInterleavings() {
        var tracker = SyntheticKeyZeroTracker()

        // Normal synthetic down/up pair
        tracker.noteSyntheticKeyDown()
        var suppressed = tracker.shouldSuppressKeyUp(keyCode: 0)
        #expect(suppressed)
        suppressed = tracker.shouldSuppressKeyUp(keyCode: 0)
        #expect(!suppressed)

        // Unrelated keyUp is never suppressed
        tracker.noteSyntheticKeyDown()
        suppressed = tracker.shouldSuppressKeyUp(keyCode: 36)
        #expect(!suppressed)
        suppressed = tracker.shouldSuppressKeyUp(keyCode: 0)
        #expect(suppressed)

        // Down-only synthetic event followed by physical 'a' resets so physical keyUp goes through
        tracker.noteSyntheticKeyDown()
        tracker.notePhysicalKeyDown(keyCode: 0)
        suppressed = tracker.shouldSuppressKeyUp(keyCode: 0)
        #expect(!suppressed)

        // Reset clears pending count (e.g. window resigns key)
        tracker.noteSyntheticKeyDown()
        tracker.reset()
        suppressed = tracker.shouldSuppressKeyUp(keyCode: 0)
        #expect(!suppressed)
    }

    #if os(macOS)
    @Test("Real CGEventKeyboardSetUnicodeString events with keyCode 0 extract expected text on macOS")
    func realCGEventExtraction() throws {
        // Plain virtualKey 0 without Unicode override stays on physical key path
        let plainA = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        let plainANS = try #require(NSEvent(cgEvent: plainA))
        #expect(SyntheticUnicodeKey.extract(
            keyCode: plainANS.keyCode, isRepeat: plainANS.isARepeat, modifiers: [],
            cgEvent: plainANS.cgEvent, characters: plainANS.characters,
            charactersIgnoringModifiers: plainANS.charactersIgnoringModifiers
        ) == nil)

        // Plain Shift+virtualKey 0 stays on physical key path
        let shiftA = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        shiftA.flags = .maskShift
        let shiftANS = try #require(NSEvent(cgEvent: shiftA))
        #expect(SyntheticUnicodeKey.extract(
            keyCode: shiftANS.keyCode, isRepeat: shiftANS.isARepeat, modifiers: [.shift],
            cgEvent: shiftANS.cgEvent, characters: shiftANS.characters,
            charactersIgnoringModifiers: shiftANS.charactersIgnoringModifiers
        ) == nil)

        // Synthetic Unicode CGEvents (like Cua Driver type_text) extract exact Unicode strings through NSEvent(cgEvent:)
        var tracker = SyntheticKeyZeroTracker()
        for sample in ["h", "A", "Hello 中文 😀", "\n", "é"] {
            let down = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
            let utf16 = Array(sample.utf16)
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            let downNS = try #require(NSEvent(cgEvent: down))
            #expect(SyntheticUnicodeKey.extract(
                keyCode: downNS.keyCode, isRepeat: downNS.isARepeat, modifiers: [],
                cgEvent: downNS.cgEvent, characters: downNS.characters,
                charactersIgnoringModifiers: downNS.charactersIgnoringModifiers
            ) == sample)
            tracker.noteSyntheticKeyDown()

            let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false))
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
            let upNS = try #require(NSEvent(cgEvent: up))
            let suppressed = tracker.shouldSuppressKeyUp(keyCode: upNS.keyCode)
            #expect(suppressed)
        }
    }
    #endif
}
