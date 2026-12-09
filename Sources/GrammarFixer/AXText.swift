import AppKit
import ApplicationServices

/// The focused text field of another app, as read through the Accessibility API.
struct AXTarget {
    let element: AXUIElement
    let pid: pid_t
    let appName: String
    let bundleID: String?
    /// Full field text.
    let value: String
    /// Current selection (UTF-16). length 0 = just a caret.
    let selection: NSRange
}

/// Method A: read / write text in place via AXUIElement.
enum AXText {
    enum ReadError: Error { case noFocusedElement, secureField, noTextValue, unreliableSelection }

    enum ApplyResult {
        /// Field now holds the corrected text.
        case applied
        /// Nothing changed: this app doesn't accept AX edits → try the clipboard method.
        case unchanged
        /// Some edits landed but not all, and it couldn't be repaired. ⌘Z in the app may help.
        case partial
    }

    private static let timeout: Float = 1.0

    static func readFocused() -> Result<AXTarget, ReadError> {
        guard let app = NSWorkspace.shared.frontmostApplication else { return .failure(.noFocusedElement) }
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(appEl, timeout)
        AXUIElementSetMessagingTimeout(sys, timeout)

        guard let el: AXUIElement = copy(appEl, kAXFocusedUIElementAttribute) ?? copy(sys, kAXFocusedUIElementAttribute)
        else { return .failure(.noFocusedElement) }
        AXUIElementSetMessagingTimeout(el, timeout)

        let role: String? = copy(el, kAXRoleAttribute)
        let subrole: String? = copy(el, kAXSubroleAttribute)
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return .failure(.secureField) }

        guard let value: String = copy(el, kAXValueAttribute), !value.isEmpty else { return .failure(.noTextValue) }
        let len = (value as NSString).length
        var sel = NSRange(location: len, length: 0)
        if let v: AXValue = copy(el, kAXSelectedTextRangeAttribute) {
            var r = CFRange()
            guard AXValueGetValue(v, .cfRange, &r), r.location >= 0, r.length >= 0, r.location + r.length <= len
            else { return .failure(.unreliableSelection) }
            sel = NSRange(location: r.location, length: r.length)
            // The app's ranges must agree with its value, or our edits would land in the wrong place.
            if sel.length > 0, let selected: String = copy(el, kAXSelectedTextAttribute),
               selected != (value as NSString).substring(with: sel) {
                return .failure(.unreliableSelection)
            }
        }
        return .success(AXTarget(element: el, pid: app.processIdentifier, appName: app.localizedName ?? "this app",
                                 bundleID: app.bundleIdentifier, value: value, selection: sel))
    }

    /// Current text of the target field, or nil if unreadable.
    static func currentValue(of t: AXTarget) -> String? { copy(t.element, kAXValueAttribute) }

    /// Applies `edits` (absolute UTF-16 ranges into `t.value`) back to front by selecting each range
    /// and replacing the selected text. Keeps rich-text formatting and lets the app record undo.
    static func apply(_ edits: [TextEdit], to t: AXTarget) async -> ApplyResult {
        let edits = edits.sanitized(length: (t.value as NSString).length)
        let expected = edits.applied(to: t.value)
        let web = isWebText(t.element)
        DebugLog.write("fix A app=\(t.bundleID ?? "?") web=\(web) edits=\(edits.map { "\($0.range)→\($0.replacement)" }) value=\(t.value.debugDescription)")

        // Web/Electron boxes (Teams, Slack, browsers) replace the whole paragraph when the
        // selected text is set, not just the selection: there, only type over the selection.
        for e in edits.reversed() where !web {
            guard await selectVerified(t, e.range, web: web),
                  AXUIElementSetAttributeValue(t.element, kAXSelectedTextAttribute as CFString,
                                               e.replacement as CFString) == .success
            else { break }
        }

        // Some apps update their value asynchronously: give them a moment before judging.
        var now = currentValue(of: t)
        for _ in 0..<8 where !web && !same(now, expected) {
            try? await Task.sleep(nanoseconds: 25_000_000)
            now = currentValue(of: t)
        }
        DebugLog.write("fix A after setSelectedText now=\(String(describing: now?.debugDescription))")
        if same(now, expected) {
            restoreSelection(t, edits: edits)
            return .applied
        }
        if same(now, t.value) {
            // The app ignores direct text edits (common in browsers). Next smoothest way: select just
            // each word and type the fix, like the user would. No whole-field redraw; undo works.
            let typed = await typeEdits(edits, into: t, web: web)
            DebugLog.write("fix A typed=\(typed) now=\(String(describing: currentValue(of: t)?.debugDescription))")
            if typed, same(await settledValue(t, expected), expected) {
                restoreSelection(t, edits: edits)
                return .applied
            }
            if same(currentValue(of: t), t.value) {
                _ = setRange(t.element, t.selection)
                return .unchanged
            }
            now = currentValue(of: t)
        }
        DebugLog.write("fix A half-applied now=\(String(describing: now?.debugDescription))")
        // Half-applied: try to land on the corrected text in one go (only plain value set left).
        // Never in web/rich text: its value is flattened (no paragraph breaks, no links), so
        // writing it back would wipe the formatting.
        if !web, isSettable(t.element, kAXValueAttribute),
           AXUIElementSetAttributeValue(t.element, kAXValueAttribute as CFString, expected as CFString) == .success,
           same(currentValue(of: t), expected) {
            restoreSelection(t, edits: edits)
            return .applied
        }
        return .partial
    }

    /// Value after giving the app a moment to update.
    private static func settledValue(_ t: AXTarget, _ expected: String) async -> String? {
        var now = currentValue(of: t)
        for _ in 0..<12 where !same(now, expected) {
            try? await Task.sleep(nanoseconds: 25_000_000)
            now = currentValue(of: t)
        }
        return now
    }

    /// Selects each edit's range through Accessibility and types the replacement with synthetic
    /// key events. Only when the app is in front, accepts selection changes, and no modifier key is held.
    private static func typeEdits(_ edits: [TextEdit], into t: AXTarget, web: Bool) async -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == t.pid else { return false }
        // Typed characters must not combine with the user's ⌥⌘ from the hotkey.
        let mods: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        for _ in 0..<75 where !CGEventSource.flagsState(.combinedSessionState).intersection(mods).isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard CGEventSource.flagsState(.combinedSessionState).intersection(mods).isEmpty else { return false }
        for e in edits.reversed() {
            guard await selectVerified(t, e.range, web: web) else { return false }
            if e.replacement.isEmpty {
                postKey(51) // Delete removes the selection
            } else {
                typeText(e.replacement)
            }
            try? await Task.sleep(nanoseconds: 15_000_000) // let the app process before the next selection
        }
        return true
    }

    /// Web text (contenteditable in browsers/Electron) exposes WebKit text markers.
    private static func isWebText(_ el: AXUIElement) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, "AXStartTextMarker" as CFString, &v) == .success && v != nil
    }

    /// Selects `r` (a range in `t.value`) and checks the app selected that same text.
    /// Web fields often count positions differently from their value (paragraph breaks, links
    /// missing from it), so nearby offsets are tried too. Never leaves a wrong selection to write into.
    private static func selectVerified(_ t: AXTarget, _ r: NSRange, web: Bool) async -> Bool {
        let ns = t.value as NSString
        // Short ranges (insertions, 1–2 letters) get a couple of characters before them as context.
        let pre = r.length >= 3 ? 0 : min(r.location, 2)
        let probe = NSRange(location: r.location - pre, length: r.length + pre)
        guard probe.length > 0 else { return setRange(t.element, r) }
        let want = norm(ns.substring(with: probe))
        if web, let p = appRange(t, r) {
            if await selectAndWait(t.element, p, text: norm(ns.substring(with: r))) { return true }
            DebugLog.write("fix A mapped \(r)→\(p) didn't select; trying offsets")
        }
        // Value can have extra chars (list bullets "•") or miss some (line breaks): look both ways.
        let shifts = web ? [0] + (1...32).flatMap { [-$0, $0] } : [0]
        for s in shifts {
            let p = NSRange(location: probe.location + s, length: probe.length)
            guard p.location >= 0, setRange(t.element, p) else { continue }
            // Chromium updates its selection asynchronously: wait for it before reading it back.
            var got: String? = copy(t.element, kAXSelectedTextAttribute)
            if web {
                for _ in 0..<6 where got.map(norm) != want {
                    try? await Task.sleep(nanoseconds: 15_000_000)
                    got = copy(t.element, kAXSelectedTextAttribute)
                }
            }
            if s == 0 { DebugLog.write("fix A select \(p) want=\(want.debugDescription) got=\(String(describing: got?.debugDescription))") }
            let ok = got.map { norm($0) == want } ?? (!web && selectedRange(t.element) == p)
            guard ok else { continue }
            if s != 0 { DebugLog.write("fix A selection shifted by \(s) for \(r)") }
            let target = NSRange(location: p.location + pre, length: r.length)
            guard setRange(t.element, target) else { return false }
            if web {
                // Confirm the final selection is exactly the text to replace (stale reads lie).
                try? await Task.sleep(nanoseconds: 30_000_000)
                let final: String? = copy(t.element, kAXSelectedTextAttribute)
                let expect = norm(ns.substring(with: r))
                if final.map(norm) != expect, !(r.length == 0 && (final ?? "").isEmpty) {
                    DebugLog.write("fix A final selection \(String(describing: final?.debugDescription)) != \(expect.debugDescription)")
                    return false
                }
            }
            return true
        }
        DebugLog.write("fix A couldn't select \(r) \(want.debugDescription)")
        return false
    }

    /// Where `r` (a range in `t.value`) is in the app's own position count: web boxes count line
    /// breaks, bullets and links differently from the value they report. Finds the same word (or,
    /// for an insertion, the text just before it) in the app's text by occurrence number.
    private static func appRange(_ t: AXTarget, _ r: NSRange) -> NSRange? {
        let ns = t.value as NSString
        let n: Int = copy(t.element, kAXNumberOfCharactersAttribute) ?? ns.length + 64
        var cf = CFRange(location: 0, length: n)
        guard let arg = AXValueCreate(.cfRange, &cf) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(t.element, kAXStringForRangeParameterizedAttribute as CFString,
                                                         arg, &out) == .success, let app = out as? String
        else { DebugLog.write("fix A no AXStringForRange"); return nil }
        if app == t.value { return r }
        let breaks = CharacterSet(charactersIn: "\u{2022}\u{fffc}").union(.newlines)
        // Needle: the word itself, or for an insertion the few characters before it (same line).
        var needle = r.length > 0 ? ns.substring(with: r) : ""
        var tail = 0
        if needle.isEmpty {
            var start = r.location
            while start > 0, r.location - start < 8,
                  let u = Unicode.Scalar(ns.character(at: start - 1)), !breaks.contains(u) { start -= 1 }
            needle = ns.substring(with: NSRange(location: start, length: r.location - start))
            tail = needle.utf16.count
        }
        guard !needle.isEmpty, needle.rangeOfCharacter(from: breaks) == nil else { return nil }
        func hits(_ s: NSString, before limit: Int? = nil) -> [Int] {
            var out: [Int] = [], from = 0
            while from < s.length {
                let f = s.range(of: needle, range: NSRange(location: from, length: s.length - from))
                if f.location == NSNotFound || (limit.map { f.location >= $0 } ?? false) { break }
                out.append(f.location); from = f.location + 1
            }
            return out
        }
        let anchor = r.location - (tail > 0 ? tail : 0)
        let inValue = hits(ns), k = hits(ns, before: anchor).count
        let inApp = hits(app as NSString)
        guard !inApp.isEmpty else { DebugLog.write("fix A \(needle.debugDescription) not in app text \(app.debugDescription)"); return nil }
        let loc = inApp.count == inValue.count && k < inApp.count ? inApp[k]
            : inApp.min(by: { abs($0 - anchor) < abs($1 - anchor) })!
        return NSRange(location: loc + tail, length: r.length)
    }

    /// Sets the selection and waits (web boxes update it late) until the app reports both that
    /// range and that text.
    private static func selectAndWait(_ el: AXUIElement, _ p: NSRange, text: String) async -> Bool {
        guard setRange(el, p) else { return false }
        for _ in 0..<20 {
            let got: String? = copy(el, kAXSelectedTextAttribute)
            if selectedRange(el) == p, p.length == 0 || got.map(norm) == text { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        DebugLog.write("fix A select \(p) want=\(text.debugDescription) got=\(String(describing: (copy(el, kAXSelectedTextAttribute) as String?)?.debugDescription))")
        return false
    }

    private static func norm(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{a0}", with: " ").filter { !$0.isNewline && $0 != "\u{fffc}" && $0 != "•" }
    }

    private static func selectedRange(_ el: AXUIElement) -> NSRange? {
        guard let v: AXValue = copy(el, kAXSelectedTextRangeAttribute) else { return nil }
        var r = CFRange()
        guard AXValueGetValue(v, .cfRange, &r) else { return nil }
        return NSRange(location: r.location, length: r.length)
    }

    /// Types text as Unicode key events (replaces the current selection).
    private static func typeText(_ s: String) {
        let src = CGEventSource(stateID: .privateState)
        let units = Array(s.utf16)
        var i = 0
        while i < units.count {
            var chunk = Array(units[i..<min(i + 16, units.count)])
            // Don't split a surrogate pair across events.
            if chunk.count == 16, UTF16.isLeadSurrogate(chunk[15]) { chunk.removeLast() }
            let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            down?.flags = []; up?.flags = []
            down?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
            i += chunk.count
        }
    }

    private static func postKey(_ code: CGKeyCode) {
        let src = CGEventSource(stateID: .privateState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)
        down?.flags = []; up?.flags = []
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    private static func same(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a == b || a.replacingOccurrences(of: "\r\n", with: "\n") == b.replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// Selection after fixing: the corrected selection if there was one, else the caret where it was.
    private static func restoreSelection(_ t: AXTarget, edits: [TextEdit]) {
        let newLength = (edits.applied(to: t.value) as NSString).length
        /// Old position → new position. Edits are sorted; a position inside an edit moves to its end.
        func map(_ pos: Int) -> Int {
            var delta = 0
            for e in edits {
                let end = e.range.location + e.range.length
                let replLen = (e.replacement as NSString).length
                if end <= pos { delta += replLen - e.range.length }
                else if e.range.location < pos { return min(e.range.location + delta + replLen, newLength) }
                else { break }
            }
            return min(max(pos + delta, 0), newLength)
        }
        let start = map(t.selection.location)
        let end = t.selection.length > 0 ? max(start, map(t.selection.location + t.selection.length)) : start
        _ = setRange(t.element, NSRange(location: start, length: end - start))
    }

    /// On-screen rectangle (Cocoa coordinates, origin bottom-left) of a text range, if the app reports it.
    static func screenRect(_ el: AXUIElement, _ r: NSRange) -> NSRect? {
        var cf = CFRange(location: r.location, length: max(r.length, 0))
        guard let param = AXValueCreate(.cfRange, &cf) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(el, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         param, &out) == .success,
              let v = out, CFGetTypeID(v) == AXValueGetTypeID()
        else { return markerRect(el, r) }
        var rect = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &rect), rect.width >= 0, rect.height > 0 else { return nil }
        // AX uses top-left origin on the primary screen; Cocoa uses bottom-left.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Rich-text boxes in Chromium/Electron (contenteditable: Claude, Slack, Notion…) don't answer
    /// AXBoundsForRange but do answer the WebKit text-marker API VoiceOver uses.
    private static func markerRect(_ el: AXUIElement, _ r: NSRange) -> NSRect? {
        func param(_ attr: String, _ p: CFTypeRef) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyParameterizedAttributeValue(el, attr as CFString, p, &out) == .success ? out : nil
        }
        guard r.length > 0,
              let start = param("AXTextMarkerForIndex", r.location as CFNumber),
              let end = param("AXTextMarkerForIndex", NSMaxRange(r) as CFNumber),
              let range = param("AXTextMarkerRangeForUnorderedTextMarkers", [start, end] as CFArray),
              let v = param("AXBoundsForTextMarkerRange", range), CFGetTypeID(v) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(v as! AXValue, .cgRect, &rect), rect.width > 0, rect.height > 0 else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func setRange(_ el: AXUIElement, _ r: NSRange) -> Bool {
        var cf = CFRange(location: r.location, length: r.length)
        guard let v = AXValueCreate(.cfRange, &cf) else { return false }
        return AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, v) == .success
    }

    private static func isSettable(_ el: AXUIElement, _ attr: String) -> Bool {
        var b = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(el, attr as CFString, &b) == .success && b.boolValue
    }

    static func copy<T>(_ el: AXUIElement, _ attr: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? T
    }
}
