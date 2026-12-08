import AppKit

/// Runs one "fix" for the hotkey:
/// Method A (Accessibility API, in place, keeps formatting) → if the app doesn't support it,
/// Method B (copy → fix → paste, user's clipboard restored).
@MainActor
final class FixController {
    private let transformer: TextTransformer
    private var busy = false

    /// Last text we replaced and what it became, for "Restore last" (step 5).
    private(set) var last: (original: String, fixed: String)?

    init(transformer: TextTransformer) { self.transformer = transformer }

    func run() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }

        if needsClipboard() { await runClipboard(knownHasSelection: nil); return }

        switch AXText.readFocused() {
        case .failure(.secureField):
            Toast.show("Password fields are never touched", symbol: "lock.fill")
        case .failure:
            await runClipboard(knownHasSelection: nil)
        case .success(let t):
            await runAccessibility(t)
        }
    }

    // MARK: Method A

    private func runAccessibility(_ t: AXTarget) async {
        // Selection → fix only that; otherwise the whole field.
        let ns = t.value as NSString
        let scope = t.selection.length > 0 ? t.selection : NSRange(location: 0, length: ns.length)
        let text = ns.substring(with: scope)
        guard hasWords(text) else { Toast.show("No text to fix", symbol: "text.cursor"); return }

        guard let local = await transformer.edits(for: text) else { engineError(); return }
        if local.isEmpty { Toast.show("No issues ✓"); return }
        let edits = local.map { $0.shifted(by: scope.location) }

        // Step 5 shows the preview here. Make sure the text didn't change meanwhile.
        guard AXText.currentValue(of: t) == t.value else {
            Toast.show("Text changed — try again", symbol: "exclamationmark.triangle.fill"); return
        }

        switch await AXText.apply(edits, to: t) {
        case .applied:
            last = (text, edits.map { $0.shifted(by: -scope.location) }.applied(to: text))
            fixedToast(edits.count)
        case .unchanged:
            // This app ignores Accessibility edits: fall back to copy & paste. Trust the AX
            // selection only if it reported one; otherwise let ⌘C find out.
            await runClipboard(knownHasSelection: t.selection.length > 0 ? true : nil)
        case .partial:
            Toast.show("Only partly fixed — press ⌘Z to undo", symbol: "exclamationmark.triangle.fill", duration: 3)
        }
    }

    // MARK: Method B

    private func runClipboard(knownHasSelection: Bool?) async {
        await Keystrokes.waitForModifierRelease()
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        let focusBefore = focusedElement(of: app)
        var hasSelection = knownHasSelection
        // Code editors copy the whole current line when nothing is selected: pasting would
        // duplicate it. Ask Accessibility instead, and select all if it can't tell.
        if hasSelection == nil, Self.copiesLineWithoutSelection(app.bundleIdentifier) {
            let sel: String? = focusBefore.flatMap { AXText.copy($0, kAXSelectedTextAttribute) }
            hasSelection = !(sel ?? "").isEmpty
        }
        let saved = ClipboardText.Snapshot.take()

        guard let c = await ClipboardText.copySelection(selectAllIfEmpty: true, knownHasSelection: hasSelection) else {
            saved.restore()
            Toast.show("Couldn't read text here", symbol: "exclamationmark.triangle.fill"); return
        }
        /// Leaves things as they were if we selected everything but won't change anything.
        func bail(_ message: String, symbol: String = "exclamationmark.triangle.fill") {
            saved.restore()
            if c.didSelectAll { Keystrokes.rightArrow() }
            Toast.show(message, symbol: symbol, duration: 2.5)
        }

        guard hasWords(c.plain) else { bail("No text to fix", symbol: "text.cursor"); return }
        guard let edits = await transformer.edits(for: c.plain) else { bail("Grammar engine error"); return }
        if edits.isEmpty { bail("No issues ✓", symbol: "checkmark.circle.fill"); return }
        let fixed = edits.applied(to: c.plain)

        // Keep formatting (bold, links, headings…) when the app copied rich text.
        var rtf: Data?, html: String?, skipped = 0
        switch RichText.apply(edits, copied: c) {
        case nil: break // plain text field
        case .success(let r): rtf = r.rtf; html = r.html; skipped = r.skipped
        case .failure(.hasAttachments):
            bail("This text has images — select just the words to fix"); return
        case .failure:
            // Pasting plain text over rich text would wipe its formatting (links, bold…).
            bail("Couldn't keep the formatting here — nothing was changed"); return
        }

        // Step 5 shows the preview here.
        // Never paste into something else: the user may have switched app or field meanwhile.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              sameElement(focusBefore, focusedElement(of: app))
        else {
            saved.restore()
            Toast.show("Focus changed — nothing was pasted", symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        let ours = await ClipboardText.paste(plain: fixed, rtf: rtf, html: html,
                                             settle: Self.isSlowToPaste(app.bundleIdentifier) ? 1.5 : 0.7)
        // If the user copied something in the meantime, keep that instead.
        if NSPasteboard.general.changeCount == ours { saved.restore() }
        last = (c.plain, fixed)
        fixedToast(edits.count - skipped)
    }

    // MARK: Helpers

    /// Apps where the Accessibility API reports text but writing it is unreliable.
    private func needsClipboard() -> Bool {
        // Hidden testing switch: defaults write io.github.antoniofurioso.grammarfixer debugForceClipboard -bool YES
        if UserDefaults.standard.bool(forKey: "debugForceClipboard") { return true }
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)
        guard let win: AXUIElement = AXText.copy(el, kAXFocusedWindowAttribute),
              let title: String = AXText.copy(win, kAXTitleAttribute) else { return false }
        // Google Docs draws its own text; always use copy & paste there.
        return ["Google Docs", "Documenti Google", "Google Documentos", "Google Dokumente"].contains { title.contains($0) }
    }

    private func focusedElement(of app: NSRunningApplication) -> AXUIElement? {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)
        return AXText.copy(el, kAXFocusedUIElementAttribute)
    }

    /// Unknown (nil) on either side counts as the same: many apps don't report focus.
    private func sameElement(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
        guard let a, let b else { return true }
        return CFEqual(a, b)
    }

    private static func copiesLineWithoutSelection(_ id: String?) -> Bool {
        guard let id else { return false }
        let exact: Set = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.apple.dt.Xcode",
                          "dev.zed.Zed", "com.todesktop.230313mzl4w4u92", "com.vscodium"]
        return exact.contains(id) || id.hasPrefix("com.jetbrains.") || id.hasPrefix("com.sublimetext.")
    }

    /// Browsers and Electron apps read the clipboard late: wait longer before restoring it.
    private static func isSlowToPaste(_ id: String?) -> Bool {
        guard let id else { return true }
        let fast: Set = ["com.apple.TextEdit", "com.apple.Notes", "com.apple.mail", "com.apple.Pages"]
        return !fast.contains(id)
    }

    private func hasWords(_ s: String) -> Bool { !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func engineError() { Toast.show("Grammar engine error", symbol: "exclamationmark.triangle.fill") }
    private func fixedToast(_ n: Int) { Toast.show(n == 1 ? "Fixed 1 issue" : "Fixed \(n) issues") }
}
