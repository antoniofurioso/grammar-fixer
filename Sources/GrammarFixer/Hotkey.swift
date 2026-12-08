import AppKit
import Carbon.HIToolbox

/// A global keyboard shortcut (key code + Carbon modifier mask).
struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    /// Key label captured when recorded, e.g. "G".
    var keyLabel: String

    static let defaultFix = Shortcut(keyCode: UInt32(kVK_ANSI_G),
                                     carbonModifiers: UInt32(optionKey | cmdKey), keyLabel: "G")
    /// ⌃⌥⌘R (⌥⌘R alone reloads pages in browsers).
    static let defaultRewrite = Shortcut(keyCode: UInt32(kVK_ANSI_R),
                                         carbonModifiers: UInt32(controlKey | optionKey | cmdKey), keyLabel: "R")

    var modifierFlags: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(controlKey) != 0 { f.insert(.control) }
        if carbonModifiers & UInt32(optionKey) != 0 { f.insert(.option) }
        if carbonModifiers & UInt32(shiftKey) != 0 { f.insert(.shift) }
        if carbonModifiers & UInt32(cmdKey) != 0 { f.insert(.command) }
        return f
    }

    var displayString: String {
        let f = modifierFlags
        return (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "")
            + (f.contains(.shift) ? "⇧" : "") + (f.contains(.command) ? "⌘" : "") + keyLabel
    }

    /// Builds a shortcut from a key event. Requires ⌘ or ⌃ (⌥ alone types characters like ©).
    init?(event: NSEvent) {
        let f = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !f.intersection([.command, .control]).isEmpty else { return nil }
        var m: UInt32 = 0
        if f.contains(.control) { m |= UInt32(controlKey) }
        if f.contains(.option) { m |= UInt32(optionKey) }
        if f.contains(.shift) { m |= UInt32(shiftKey) }
        if f.contains(.command) { m |= UInt32(cmdKey) }
        keyCode = UInt32(event.keyCode)
        carbonModifiers = m
        keyLabel = Shortcut.label(for: event)
    }

    init(keyCode: UInt32, carbonModifiers: UInt32, keyLabel: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.keyLabel = keyLabel
    }

    private static func label(for e: NSEvent) -> String {
        switch Int(e.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default:
            // ⌥ changes characters (⌥G = ©), so use the unmodified layout character.
            let s = e.charactersIgnoringModifiers?.uppercased() ?? ""
            let unusable = s.unicodeScalars.contains {
                $0.properties.generalCategory == .control || (0xF700...0xF8FF).contains($0.value)
            }
            return s.isEmpty || unusable
                ? "#\(e.keyCode)" : s
        }
    }
}

/// Registers global hotkeys via Carbon (works without Accessibility permission, no dependencies).
@MainActor
final class HotkeyCenter {
    static let shared = HotkeyCenter()

    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var registered: [UInt32: Shortcut] = [:]
    private var actions: [UInt32: () -> Void] = [:]
    private var handlerInstalled = false
    fileprivate static let signature: OSType = 0x4752_4658 // "GRFX"
    private static let probeID: UInt32 = 0xFFFF

    /// True while the Preferences recorder is capturing keys; hotkeys stay unregistered.
    var isRecording = false

    /// Registers (or replaces) hotkey `id`. Returns false if macOS refused (e.g. taken by
    /// another app); in that case any previously registered shortcut for `id` is kept.
    @discardableResult
    func register(id: UInt32, _ shortcut: Shortcut, action: @escaping () -> Void) -> Bool {
        if registered[id] == shortcut, refs[id] != nil { actions[id] = action; return true } // already active
        guard installHandlerIfNeeded() else { return false }
        // The same combo can't be registered twice: release ours first, put it back on failure.
        let oldShortcut = registered[id], oldAction = actions[id]
        unregister(id: id)
        guard let ref = rawRegister(id: id, shortcut) else {
            if let oldShortcut, let oldAction, let back = rawRegister(id: id, oldShortcut) {
                refs[id] = back; registered[id] = oldShortcut; actions[id] = oldAction
            }
            return false
        }
        refs[id] = ref
        registered[id] = shortcut
        actions[id] = action
        return true
    }

    /// Whether macOS would accept this shortcut (not taken by another app).
    func isAvailable(_ shortcut: Shortcut) -> Bool {
        guard let ref = rawRegister(id: Self.probeID, shortcut) else { return false }
        UnregisterEventHotKey(ref)
        return true
    }

    private func rawRegister(id: UInt32, _ shortcut: Shortcut) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers,
                                         EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        return status == noErr ? ref : nil
    }

    func unregister(id: UInt32) {
        if let ref = refs.removeValue(forKey: id) { UnregisterEventHotKey(ref) }
        registered[id] = nil
        actions[id] = nil
    }

    fileprivate func fire(id: UInt32) { actions[id]?() }

    private func installHandlerIfNeeded() -> Bool {
        guard !handlerInstalled else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard st == noErr, hk.signature == HotkeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            let id = hk.id
            // Hop so the Carbon handler returns first. Step 3 must also wait for the user to
            // release ⌥⌘ before synthesizing keystrokes.
            DispatchQueue.main.async { MainActor.assumeIsolated { HotkeyCenter.shared.fire(id: id) } }
            return noErr
        }, 1, &spec, nil, nil)
        handlerInstalled = status == noErr
        return handlerInstalled
    }
}
