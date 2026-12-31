import AppKit

/// Runs one "fix" or "rewrite" for a hotkey:
/// Method A (Accessibility API, in place, keeps formatting) → if the app doesn't support it,
/// Method B (copy → fix → paste, user's clipboard restored).
@MainActor
final class FixController {
    enum Kind { case fix, rewrite }
    struct Message: Error { let text: String }

    /// What "Restore last" can undo.
    private enum LastFix {
        case inPlace(element: AXUIElement, pid: pid_t, original: String, fixed: String)
        case copied(original: String)
    }

    private let engine: CheckEngine
    private(set) var busy = false
    private var forcePreview = false
    private var last: LastFix?
    var canRestore: Bool { last != nil }

    init(engine: CheckEngine) { self.engine = engine }

    /// `forcePreview`: e.g. for grammarfixer:// links, which any app or web page could open.
    func run(_ kind: Kind, forcePreview: Bool = false) async {
        guard !busy else { return }
        busy = true
        self.forcePreview = forcePreview
        defer { busy = false; self.forcePreview = false }

        if needsClipboard() { await runClipboard(kind, knownHasSelection: nil); return }
        if let app = NSWorkspace.shared.frontmostApplication, BrowserAccessibility.enableIfNeeded(app) {
            try? await Task.sleep(nanoseconds: 300_000_000) // let the browser build its accessibility tree
        }

        let read = AXText.readFocused()
        if case .failure(let e) = read { DebugLog.write("fix readFocused failed: \(e) → clipboard") }
        switch read {
        case .failure(.secureField):
            Toast.show("Password fields are never touched", symbol: "lock.fill")
        case .failure:
            await runClipboard(kind, knownHasSelection: nil)
        case .success(let t):
            await runAccessibility(kind, t)
        }
    }

    // MARK: Engine

    /// Edits for `text`, or a message to show.
    private func proposal(_ kind: Kind, _ text: String) async -> Result<[TextEdit], Message> {
        switch kind {
        case .fix:
            let deep = Settings.aiProofread && !Settings.ollamaModel.isEmpty
            if deep { Toast.show("Checking…", symbol: "text.magnifyingglass", duration: 30) }
            let e = await EngineFixer(engine: engine, options: .current(ai: true)).edits(for: text)
            if deep { Toast.hide() }
            guard let e else { return .failure(Message(text: "Grammar engine error")) }
            return .success(e)
        case .rewrite:
            Toast.show("Rewriting…", symbol: "sparkles", duration: 60)
            // Fix grammar first, then let the model rewrite: smaller models do better on clean input.
            let base = (await EngineFixer(engine: engine, options: .current(ai: false)).edits(for: text))
                .map { $0.applied(to: text) } ?? text
            switch await OllamaRewriter.fromSettings().rewrite(base) {
            case .success(let out): Toast.hide(); return .success(WordDiff.edits(from: text, to: out))
            case .failure(let f): Toast.hide(); return .failure(Message(text: f.localizedDescription))
            }
        }
    }

    private func needsPreview(_ kind: Kind) -> Bool { kind == .rewrite || forcePreview || Settings.showPreview }
    private func title(_ kind: Kind) -> String { kind == .fix ? "Fix grammar" : "AI rewrite" }

    // MARK: Method A

    private func runAccessibility(_ kind: Kind, _ t: AXTarget) async {
        // Selection → fix only that; otherwise the whole field.
        let ns = t.value as NSString
        let scope = t.selection.length > 0 ? t.selection : NSRange(location: 0, length: ns.length)
        let text = ns.substring(with: scope)
        guard hasWords(text) else { Toast.show("No text to fix", symbol: "text.cursor"); return }

        let local: [TextEdit]
        switch await proposal(kind, text) {
        case .failure(let m): Toast.show(m.text, symbol: "exclamationmark.triangle.fill", duration: 3.5); return
        case .success(let e): local = e
        }
        if local.isEmpty { Toast.show(kind == .fix ? "No issues ✓" : "Nothing to change ✓"); return }
        let edits = local.map { $0.shifted(by: scope.location) }

        if needsPreview(kind) {
            let anchor = AXText.screenRect(t.element, scope)
            let app = NSRunningApplication(processIdentifier: t.pid)
            guard await PreviewPanel.shared.ask(title: title(kind), original: text, edits: local,
                                                anchor: anchor, returnTo: app) else { return }
        }
        // Make sure the text didn't change meanwhile.
        guard AXText.currentValue(of: t) == t.value else {
            Toast.show("Text changed — try again", symbol: "exclamationmark.triangle.fill"); return
        }

        switch await AXText.apply(edits, to: t) {
        case .applied:
            last = .inPlace(element: t.element, pid: t.pid, original: t.value, fixed: edits.applied(to: t.value))
            fixedToast(edits.count)
        case .unchanged:
            // This app ignores Accessibility edits: fall back to copy & paste (no second preview).
            await runClipboard(kind, knownHasSelection: t.selection.length > 0 ? true : nil, preApproved: (text, local))
        case .partial:
            Toast.show("Only partly fixed — press ⌘Z to undo", symbol: "exclamationmark.triangle.fill", duration: 3)
        }
    }

    // MARK: Method B

    /// `preApproved`: text + edits the user already accepted in a preview (reused if the copy matches).
    private func runClipboard(_ kind: Kind, knownHasSelection: Bool?, preApproved: (String, [TextEdit])? = nil) async {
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
        // Give the user their clipboard back right away (the preview may stay open a while).
        saved.restore()
        func bail(_ message: String, symbol: String = "exclamationmark.triangle.fill") {
            if c.didSelectAll { Keystrokes.rightArrow() }
            Toast.show(message, symbol: symbol, duration: 2.5)
        }

        guard hasWords(c.plain) else { bail("No text to fix", symbol: "text.cursor"); return }
        let edits: [TextEdit]
        if let pre = preApproved, pre.0 == c.plain {
            edits = pre.1
        } else {
            switch await proposal(kind, c.plain) {
            case .failure(let m): bail(m.text); return
            case .success(let e): edits = e
            }
        }
        if edits.isEmpty { bail(kind == .fix ? "No issues ✓" : "Nothing to change ✓", symbol: "checkmark.circle.fill"); return }
        let fixed = edits.applied(to: c.plain)

        // Keep formatting (bold, links, headings…) when the app copied rich text.
        var rtf: Data?, html: String?, skipped = 0
        DebugLog.write("fix B plain=\(c.plain.debugDescription) rtf=\(c.rtf != nil) html=\(c.html.map { String($0.prefix(600)) } ?? "nil")")
        switch RichText.apply(edits, copied: c) {
        case nil: break // plain text field
        case .success(let r): rtf = r.rtf; html = r.html; skipped = r.skipped
        case .failure(.hasAttachments):
            bail("This text has images — select just the words to fix"); return
        case .failure:
            // Pasting plain text over rich text would wipe its formatting (links, bold…).
            bail("Couldn't keep the formatting here — nothing was changed"); return
        }

        if needsPreview(kind) && preApproved == nil {
            guard await PreviewPanel.shared.ask(title: title(kind), original: c.plain, edits: edits,
                                                anchor: nil, returnTo: app) else {
                if c.didSelectAll { Keystrokes.rightArrow() }
                return
            }
        }

        // Never paste into something else: the user may have switched app or field meanwhile.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              sameElement(focusBefore, focusedElement(of: app))
        else {
            Toast.show("Focus changed — nothing was pasted", symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        let before = ClipboardText.Snapshot.take()
        let ours = await ClipboardText.paste(plain: fixed, rtf: rtf, html: html,
                                             settle: Self.isSlowToPaste(app.bundleIdentifier) ? 1.5 : 0.7)
        // If the user copied something in the meantime, keep that instead.
        if NSPasteboard.general.changeCount == ours { before.restore() }
        last = .copied(original: c.plain)
        fixedToast(edits.count - skipped)
    }

    // MARK: Restore last

    func restoreLast() async {
        guard !busy, let last else { return }
        switch last {
        case .inPlace(let el, let pid, let original, let fixed):
            let current: String? = AXText.copy(el, kAXValueAttribute)
            if current == fixed {
                let t = AXTarget(element: el, pid: pid, appName: "", bundleID: nil, value: fixed,
                                 selection: NSRange(location: (fixed as NSString).length, length: 0))
                if await AXText.apply(WordDiff.edits(from: fixed, to: original), to: t) == .applied {
                    self.last = nil
                    Toast.show("Restored original", symbol: "arrow.uturn.backward.circle.fill")
                    return
                }
            }
            copyForManualRestore(original)
        case .copied(let original):
            copyForManualRestore(original)
        }
    }

    private func copyForManualRestore(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        Toast.show("Original text copied — paste it to restore", symbol: "doc.on.clipboard", duration: 3)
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
    private func fixedToast(_ n: Int) { Toast.show(n == 1 ? "Fixed 1 issue" : "Fixed \(n) issues") }
}
