import AppKit
import Carbon.HIToolbox

/// Synthesized key presses for the clipboard fallback (Method B). Needs Accessibility permission.
@MainActor
enum Keystrokes {
    /// Waits (up to `timeout`) until the user has let go of ⌘⌥⌃⇧ from the hotkey,
    /// otherwise our ⌘C would arrive as ⌥⌘C.
    static func waitForModifierRelease(timeout: TimeInterval = 1.5) async {
        let mask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if CGEventSource.flagsState(.combinedSessionState).intersection(mask).isEmpty { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    static func selectAll() { command("a", fallback: kVK_ANSI_A) }
    static func copy() { command("c", fallback: kVK_ANSI_C) }
    static func paste() { command("v", fallback: kVK_ANSI_V) }
    static func rightArrow() { press(CGKeyCode(kVK_RightArrow), flags: []) }

    /// ⌘+letter using the key that produces `letter` in the current keyboard layout
    /// (on AZERTY the "A" key is where QWERTY has "Q": ANSI key codes would send ⌘Q!).
    private static func command(_ letter: Character, fallback: Int) {
        press(CGKeyCode(keyCode(for: letter) ?? fallback), flags: .maskCommand)
    }

    private static func keyCode(for letter: Character) -> Int? {
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> Int? in
            guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            for code in 0..<128 {
                var dead: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var len = 0
                let st = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                        &dead, chars.count, &len, &chars)
                if st == noErr, len == 1, Character(UnicodeScalar(chars[0]) ?? " ") == letter { return code }
            }
            return nil
        }
    }

    private static func press(_ key: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .privateState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
