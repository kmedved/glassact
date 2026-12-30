#if os(macOS)
import Carbon
public import CoreGraphics
#endif

/// Detects synthetic macOS Unicode keyboard events posted with dummy `keyCode == 0`
/// (e.g., `CGEventKeyboardSetUnicodeString` used by automation tools like Cua Driver's
/// `type_text`) without disturbing real physical `keyCode 0` presses (`a`/`A`, key repeat,
/// shortcuts, dead keys, or non-US layouts where `keyCode 0` maps to another character).
public enum SyntheticUnicodeKey {
    public struct Modifiers: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let shift    = Modifiers(rawValue: 1 << 0)
        public static let capsLock = Modifiers(rawValue: 1 << 1)
        public static let control  = Modifiers(rawValue: 1 << 2)
        public static let option   = Modifiers(rawValue: 1 << 3)
        public static let command  = Modifiers(rawValue: 1 << 4)
    }

    /// Returns the Unicode string to forward on a human text path when the event is a
    /// synthetic `keyCode == 0` Unicode override; returns `nil` for all physical keystrokes,
    /// repeats, shortcuts, dead-key completions, and non-typable control characters.
    public static func extract(
        keyCode: UInt16,
        isRepeat: Bool,
        modifiers: Modifiers,
        cgUnicode: String?,
        characters: String?,
        charactersIgnoringModifiers: String?,
        expectedKeyZero: String?,
        expectedUnshiftedKeyZero: String?
    ) -> String? {
        guard keyCode == 0, !isRepeat else { return nil }
        guard modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }

        let candidate: String
        if let cgUnicode, !cgUnicode.isEmpty {
            candidate = cgUnicode
        } else if let characters, !characters.isEmpty {
            candidate = characters
        } else {
            return nil
        }

        // Dead-key completion (e.g., Option+E then physical 'a' producing "á"):
        // `charactersIgnoringModifiers` still matches physical keyCode 0 while `characters`
        // holds the composed glyph. Keep it on the physical key path so the remote Mac
        // completes the dead key it already received.
        if let ignoring = charactersIgnoringModifiers, !ignoring.isEmpty,
           ignoring == expectedKeyZero || ignoring == expectedUnshiftedKeyZero,
           candidate != ignoring {
            return nil
        }

        let hasShiftOrCaps = modifiers.contains(.shift) || modifiers.contains(.capsLock)
        if hasShiftOrCaps {
            if candidate == expectedKeyZero || candidate == expectedUnshiftedKeyZero {
                return nil
            }
        } else {
            if candidate == expectedUnshiftedKeyZero {
                return nil
            }
        }

        guard isTypableUnicode(candidate) else { return nil }
        return candidate
    }

    /// Printable Unicode plus Return/Tab (`\n`, `\r`, `\t`), excluding non-whitespace
    /// control characters and macOS private-use function-key sentinels (`U+F700...U+F8FF`).
    public static func isTypableUnicode(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            if scalar.value >= 0xF700 && scalar.value <= 0xF8FF { return false }
            return scalar.properties.generalCategory != .control
                || scalar == "\n" || scalar == "\r" || scalar == "\t"
        }
    }

    #if os(macOS)
    /// Reads the raw UTF-16 Unicode string attached to a `CGEvent`, if non-empty.
    public static func unicodeString(from cgEvent: CGEvent) -> String? {
        var actualLength = 0
        cgEvent.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &actualLength, unicodeString: nil)
        guard actualLength > 0 else { return nil }
        let count = min(actualLength, 256)
        var buffer = [UniChar](repeating: 0, count: count)
        var readLength = 0
        cgEvent.keyboardGetUnicodeString(maxStringLength: count, actualStringLength: &readLength, unicodeString: &buffer)
        guard readLength > 0 else { return nil }
        return String(utf16CodeUnits: buffer, count: min(readLength, count))
    }

    /// Translates virtual `keyCode 0` on the current keyboard layout for the given Shift/CapsLock state.
    public static func layoutCharacterForKeyZero(modifiers: Modifiers, keyboardType: UInt32? = nil) -> String? {
        let layoutData: CFData? = {
            if let current = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
               let raw = TISGetInputSourceProperty(current, kTISPropertyUnicodeKeyLayoutData) {
                return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            }
            if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
               let raw = TISGetInputSourceProperty(ascii, kTISPropertyUnicodeKeyLayoutData) {
                return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
            }
            return nil
        }()
        guard let layoutData, let bytePtr = CFDataGetBytePtr(layoutData) else { return nil }
        let layout = UnsafeRawPointer(bytePtr).assumingMemoryBound(to: UCKeyboardLayout.self)
        var modState: UInt32 = 0
        if modifiers.contains(.shift) { modState |= UInt32(shiftKey >> 8) }
        if modifiers.contains(.capsLock) { modState |= UInt32(alphaLock >> 8) }
        let kbType = (keyboardType ?? 0) != 0 ? keyboardType! : UInt32(LMGetKbdType())
        var deadKeyState: UInt32 = 0
        var actualLength = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(
            layout,
            0,
            UInt16(kUCKeyActionDown),
            modState,
            kbType,
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            chars.count,
            &actualLength,
            &chars
        )
        guard status == noErr, actualLength > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: actualLength)
    }

    /// Convenience macOS entry point combining `CGEvent` Unicode extraction and current layout lookup.
    public static func extract(
        keyCode: UInt16,
        isRepeat: Bool,
        modifiers: Modifiers,
        cgEvent: CGEvent?,
        characters: String?,
        charactersIgnoringModifiers: String?
    ) -> String? {
        guard keyCode == 0, !isRepeat, modifiers.isDisjoint(with: [.command, .control, .option]) else {
            return nil
        }
        let cgUnicode = cgEvent.flatMap(unicodeString(from:))
        let kbType = cgEvent.map { UInt32(clamping: $0.getIntegerValueField(.keyboardEventKeyboardType)) }
        let expectedUnshifted = layoutCharacterForKeyZero(modifiers: [], keyboardType: kbType) ?? "a"
        let hasShiftOrCaps = modifiers.contains(.shift) || modifiers.contains(.capsLock)
        let expected = hasShiftOrCaps
            ? (layoutCharacterForKeyZero(modifiers: modifiers.intersection([.shift, .capsLock]), keyboardType: kbType) ?? "A")
            : expectedUnshifted
        return extract(
            keyCode: keyCode,
            isRepeat: isRepeat,
            modifiers: modifiers,
            cgUnicode: cgUnicode,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            expectedKeyZero: expected,
            expectedUnshiftedKeyZero: expectedUnshifted
        )
    }
    #endif
}

/// Tracks suppressed synthetic `keyCode == 0` keyDowns so their matching `keyUp` events
/// are dropped cleanly without ever leaving a real physical `'a'` stuck down.
public struct SyntheticKeyZeroTracker: Sendable, Equatable {
    private var suppressedCount = 0

    public init() {}

    public mutating func noteSyntheticKeyDown() {
        suppressedCount += 1
    }

    public mutating func notePhysicalKeyDown(keyCode: UInt16) {
        if keyCode == 0 { suppressedCount = 0 }
    }

    public mutating func shouldSuppressKeyUp(keyCode: UInt16) -> Bool {
        guard keyCode == 0, suppressedCount > 0 else { return false }
        suppressedCount -= 1
        return true
    }

    public mutating func reset() {
        suppressedCount = 0
    }
}
