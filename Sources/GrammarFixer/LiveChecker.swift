import AppKit

/// Opt-in debug log: defaults write io.github.antoniofurioso.grammarfixer debugLive -bool true
/// → ~/Library/Logs/GrammarFixer-debug.log
enum DebugLog {
    static let on = UserDefaults.standard.bool(forKey: "debugLive")
    static func write(_ s: @autoclosure () -> String) {
        guard on else { return }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/GrammarFixer-debug.log")
        let line = "\(Date()) \(s())\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(to: url, atomically: false, encoding: .utf8) }
    }
}

/// Squiggly underlines under mistakes while you type, in apps that report text positions through
/// the Accessibility API (Mac apps, Safari). Hover an underline to see the suggestion; click it to apply.
@MainActor
final class LiveChecker {
    private let engine: CheckEngine
    private let overlay = UnderlineOverlay()
    private let popover = SuggestionPopover()
    private var timer: Timer?
    private var mouseMonitor: Any?

    // Current field
    private var element: AXUIElement?
    private var pid: pid_t = 0
    private var value = ""
    private var lints: [Issue] = []
    private var lastChange = Date.distantPast
    private var lintedValue: String?
    private var linting = false

    /// Called when the user clicks "Add to dictionary" in the popover.
    var onAddWord: ((String) -> Void)?

    init(engine: CheckEngine) { self.engine = engine }

    func setEnabled(_ on: Bool) {
        if on, timer == nil {
            let t = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common) // keep running while menus are open
            timer = t
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
                MainActor.assumeIsolated { self?.mouseMoved() }
            }
        } else if !on {
            timer?.invalidate(); timer = nil
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
            clear()
        }
    }

    /// Re-check now (e.g. after the personal dictionary or rule categories changed).
    func invalidate() { lintedValue = nil; drawnKey = nil }

    private func clear() {
        element = nil; lints = []; value = ""; lintedValue = nil; drawnKey = nil; rects = []
        overlay.show([])
        popover.hide()
    }

    // MARK: Polling

    private func tick() {
        log("tick trusted=\(Accessibility.isTrusted) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")")
        guard !Settings.isPaused, Accessibility.isTrusted,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { if !popover.isMouseInside { clear() }; return }

        // The browser extension underlines inside web pages itself: don't draw a second set.
        if BrowserExtension.covers(app.bundleIdentifier) {
            if element != nil, !popover.isMouseInside { clear() }
            return
        }
        BrowserAccessibility.enableIfNeeded(app)
        let appEl = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        guard let el: AXUIElement = AXText.copy(appEl, kAXFocusedUIElementAttribute) else { clear(); return }
        AXUIElementSetMessagingTimeout(el, 0.25)
        let role: String? = AXText.copy(el, kAXRoleAttribute)
        let subrole: String? = AXText.copy(el, kAXSubroleAttribute)
        log("tick app=\(app.localizedName ?? "?") role=\(role ?? "nil") sub=\(subrole ?? "nil") chars=\(String(describing: AXText.copy(el, kAXNumberOfCharactersAttribute) as Int?))")
        let count: Int? = AXText.copy(el, kAXNumberOfCharactersAttribute)
        let textRole = ["AXTextArea", "AXTextField", "AXComboBox", "AXSearchField"].contains(role ?? "")
        // Rich-text boxes on web pages (contenteditable) report other roles but are editable.
        var editable = DarwinBoolean(false)
        let isEditable = !textRole && AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &editable) == .success
            && editable.boolValue
        guard textRole || isEditable,
              subrole != "AXSecureTextField", (count ?? 0) <= 20_000,
              let v: String = AXText.copy(el, kAXValueAttribute), (v as NSString).length <= 20_000
        else { clear(); return }

        if element == nil || !CFEqual(element!, el) {
            element = el; pid = app.processIdentifier; lints = []; lintedValue = nil
            if Self.debug {
                var names: CFArray?; AXUIElementCopyParameterizedAttributeNames(el, &names)
                var attrs: CFArray?; AXUIElementCopyAttributeNames(el, &attrs)
                log("element params=\(names as? [String] ?? []) attrs=\(attrs as? [String] ?? [])")
                var cf = CFRange(location: 0, length: 1); let pr = AXValueCreate(.cfRange, &cf)!
                var out: CFTypeRef?
                let e1 = AXUIElementCopyParameterizedAttributeValue(el, "AXBoundsForRange" as CFString, pr, &out)
                log("probe boundsForRange err=\(e1.rawValue) out=\(String(describing: out))")
                var m: CFTypeRef?; let e2 = AXUIElementCopyAttributeValue(el, "AXStartTextMarker" as CFString, &m)
                log("probe startMarker err=\(e2.rawValue) type=\(m.map { CFGetTypeID($0) } ?? 0)")
                if let m {
                    var n: CFTypeRef?
                    let e3 = AXUIElementCopyParameterizedAttributeValue(el, "AXNextTextMarkerForTextMarker" as CFString, m, &n)
                    var rg: CFTypeRef?
                    let e4 = n.map { AXUIElementCopyParameterizedAttributeValue(el, "AXTextMarkerRangeForUnorderedTextMarkers" as CFString, [m, $0] as CFArray, &rg) }
                    var b: CFTypeRef?; var s: CFTypeRef?
                    let e5 = rg.map { AXUIElementCopyParameterizedAttributeValue(el, "AXBoundsForTextMarkerRange" as CFString, $0, &b) }
                    _ = rg.map { AXUIElementCopyParameterizedAttributeValue(el, "AXStringForTextMarkerRange" as CFString, $0, &s) }
                    log("probe next=\(e3.rawValue) range=\(String(describing: e4?.rawValue)) bounds=\(String(describing: e5?.rawValue)) b=\(String(describing: b)) s=\(String(describing: s))")
                }
            }
        }
        if v != value { value = v; lastChange = Date(); lints = []; popover.hide() }

        // Lint after a short pause in typing.
        if lintedValue != value, Date().timeIntervalSince(lastChange) > 0.5, !linting {
            linting = true
            let text = value
            Task {
                // Fast pass (Harper + LanguageTool), then the slower AI pass merged in.
                let quick = await self.engine.check(text, .current(ai: false)) ?? []
                guard self.publish(quick, for: text) else { self.linting = false; return }
                if Settings.aiProofreadLive, (text as NSString).length <= 1500 {
                    let deep = await self.engine.check(text, .current(ai: true)) ?? quick
                    _ = self.publish(deep, for: text)
                }
                self.linting = false
            }
        }
        redraw() // windows move and scroll: refresh positions every tick
    }

    /// Shows results if the text is still the same. Returns false if it changed meanwhile.
    private func publish(_ result: [Issue], for text: String) -> Bool {
        guard text == value else { return false }
        let len = (text as NSString).length
        lints = result.filter { ($0.suggestion != nil || $0.kind == "Spelling") && NSMaxRange($0.range) <= len && $0.range.length > 0 }
        lintedValue = text
        drawnKey = nil
        log("linted chars=\(len) issues=\(lints.count) sources=\(Set(lints.map(\.source.rawValue)))")
        redraw()
        return true
    }

    private var rects: [(NSRect, Issue)] = []

    private static var debug: Bool { DebugLog.on }
    private func log(_ s: @autoclosure () -> String) { DebugLog.write(s()) }

    private var drawnKey: String?

    private func redraw() {
        guard let el = element, !lints.isEmpty else { rects = []; drawnKey = nil; overlay.show([]); return }
        let fieldFrame = frame(of: el)
        // Only the visible part of the text; recompute positions only when something moved.
        var visible = NSRange(location: 0, length: (value as NSString).length)
        if let v: AXValue = AXText.copy(el, kAXVisibleCharacterRangeAttribute) {
            var r = CFRange(); if AXValueGetValue(v, .cfRange, &r) { visible = NSRange(location: r.location, length: r.length) }
        }
        let key = "\(value.hashValue)|\(String(describing: fieldFrame))|\(visible)|\(lints.count)"
        if key == drawnKey { return }

        let deadline = Date().addingTimeInterval(0.08) // keep the main thread responsive
        var out: [(NSRect, Issue)] = []
        for l in lints where NSIntersectionRange(l.range, visible).length > 0 {
            if out.count >= 60 || Date() > deadline { break }
            // Scrolled-away text reports positions outside the field's frame: skip those.
            guard let r = AXText.screenRect(el, l.range), r.width > 0,
                  fieldFrame.map({ $0.insetBy(dx: -2, dy: -2).contains(r) }) ?? true else { continue }
            out.append((r, l))
        }
        if Date() <= deadline { drawnKey = key } // incomplete pass: try again next tick
        log("redraw lints=\(lints.count) drawn=\(out.count) field=\(String(describing: fieldFrame)) visible=\(visible) firstRect=\(String(describing: lints.first.flatMap { AXText.screenRect(el, $0.range) }))")
        rects = out
        overlay.show(out.map { ($0.0, Self.color(for: $0.1.kind)) })
    }

    private func frame(of el: AXUIElement) -> NSRect? {
        guard let posV: AXValue = AXText.copy(el, kAXPositionAttribute),
              let sizeV: AXValue = AXText.copy(el, kAXSizeAttribute) else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(posV, .cgPoint, &p); AXValueGetValue(sizeV, .cgSize, &s)
        let h = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: p.x, y: h - p.y - s.height, width: s.width, height: s.height)
    }

    private static func color(for kind: String) -> NSColor {
        switch kind {
        case "Spelling", "Typo": .systemRed
        case "Style", "Readability", "Enhancement", "Redundancy", "Formatting": .systemBlue
        case "AI": .systemPurple
        default: .systemOrange
        }
    }

    // MARK: Hover → suggestion

    private func mouseMoved() {
        let m = NSEvent.mouseLocation
        if popover.isMouseInside { return }
        guard let hit = rects.first(where: { $0.0.insetBy(dx: -1, dy: -3).contains(m) }) else {
            popover.hideSoon(); return
        }
        let lint = hit.1
        let ns = value as NSString
        guard NSMaxRange(lint.range) <= ns.length else { return }
        let word = ns.substring(with: lint.range)
        let snapshot = value
        popover.show(lint: lint, word: word, below: hit.0,
                     apply: { [weak self] in self?.apply(lint, word: word, snapshot: snapshot) },
                     addWord: lint.kind == "Spelling" || lint.kind == "Typo" ? { [weak self] in
                         self?.onAddWord?(word); self?.invalidate()
                     } : nil)
    }

    /// Applies one suggestion, only if the text is exactly what the popover was shown for.
    private func apply(_ lint: Issue, word: String, snapshot: String) {
        popover.hide()
        guard let el = element, let s = lint.suggestion,
              let current: String = AXText.copy(el, kAXValueAttribute), current == snapshot,
              NSMaxRange(lint.range) <= (current as NSString).length,
              (current as NSString).substring(with: lint.range) == word
        else { Toast.show("Text changed — hover again", symbol: "exclamationmark.triangle.fill"); return }
        // Keep the user's cursor where it was (AXText.apply restores this selection, shifted).
        var caret = NSRange(location: (current as NSString).length, length: 0)
        if let v: AXValue = AXText.copy(el, kAXSelectedTextRangeAttribute) {
            var r = CFRange(); if AXValueGetValue(v, .cfRange, &r) { caret = NSRange(location: r.location, length: r.length) }
        }
        let t = AXTarget(element: el, pid: pid, appName: "", bundleID: nil, value: current, selection: caret)
        Task {
            let edit = TextEdit(range: lint.range, replacement: s, message: lint.message)
            let r = await AXText.apply([edit], to: t)
            if r != .applied { Toast.show("Couldn't change it here", symbol: "exclamationmark.triangle.fill") }
            self.invalidate()
        }
    }
}

// MARK: - Overlay

/// Click-through transparent windows (one per screen: a window spanning displays is only shown
/// on one of them) that draw the squiggles.
@MainActor
private final class UnderlineOverlay {
    private var windows: [(NSWindow, SquiggleView)] = []
    private var screenFrames: [NSRect] = []

    func show(_ items: [(NSRect, NSColor)]) {
        if items.isEmpty {
            for (w, v) in windows { v.items = []; w.orderOut(nil) }
            return
        }
        let frames = NSScreen.screens.map(\.frame)
        if frames != screenFrames { rebuild(frames) }
        for (w, v) in windows {
            let mine = items.filter { w.frame.intersects($0.0) }
            v.items = mine
            v.origin = w.frame.origin
            v.needsDisplay = true
            if mine.isEmpty { w.orderOut(nil) } else { w.orderFrontRegardless() }
        }
    }

    private func rebuild(_ frames: [NSRect]) {
        for (w, _) in windows { w.orderOut(nil) }
        windows = frames.map { f in
            let w = NSWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.ignoresMouseEvents = true
            w.hasShadow = false
            w.level = .floating
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let v = SquiggleView(frame: NSRect(origin: .zero, size: f.size))
            w.contentView = v
            w.setFrame(f, display: false)
            return (w, v)
        }
        screenFrames = frames
    }
}

private final class SquiggleView: NSView {
    var items: [(NSRect, NSColor)] = []
    var origin: NSPoint = .zero

    override func draw(_ dirtyRect: NSRect) {
        for (r, color) in items {
            let y = r.minY - origin.y + 1
            let x0 = r.minX - origin.x, x1 = r.maxX - origin.x
            let path = NSBezierPath()
            path.lineWidth = 1.4
            var x = x0, up = true
            path.move(to: NSPoint(x: x, y: y))
            while x < x1 {
                x = min(x + 2.5, x1)
                path.line(to: NSPoint(x: x, y: up ? y + 1.6 : y))
                up.toggle()
            }
            color.withAlphaComponent(0.9).setStroke()
            path.stroke()
        }
    }
}

// MARK: - Popover

@MainActor
private final class SuggestionPopover {
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var shownFor: NSRange?

    var isMouseInside: Bool { panel.map { $0.isVisible && $0.frame.contains(NSEvent.mouseLocation) } ?? false }

    func show(lint: Issue, word: String, below r: NSRect, apply: @escaping () -> Void, addWord: (() -> Void)?) {
        hideWork?.cancel()
        if shownFor == lint.range, panel?.isVisible == true { return }
        shownFor = lint.range
        panel?.orderOut(nil)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        let msg = NSTextField(wrappingLabelWithString: lint.message.replacingOccurrences(of: "`", with: "\""))
        msg.font = .systemFont(ofSize: 12)
        msg.textColor = .secondaryLabelColor
        msg.preferredMaxLayoutWidth = 280
        stack.addArrangedSubview(msg)
        let buttons = NSStackView()
        buttons.spacing = 6
        if let s = lint.suggestion {
            let b = ActionButton(title: s.isEmpty ? "Remove “\(word)”" : s, action: apply)
            b.bezelColor = .controlAccentColor
            b.keyEquivalent = "\r"
            buttons.addArrangedSubview(b)
        }
        if let addWord { buttons.addArrangedSubview(ActionButton(title: "Add to dictionary", action: addWord)) }
        stack.addArrangedSubview(buttons)

        let size = stack.fittingSize
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .popover
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.addSubview(stack)
        stack.frame = bg.bounds
        p.contentView = bg
        p.setFrameOrigin(Self.origin(size: size, word: r))
        p.orderFrontRegardless()
        panel = p
    }

    /// Just below the word, or just above it when there's no room below; kept on the word's screen.
    static func origin(size: NSSize, word r: NSRect) -> NSPoint {
        let center = NSPoint(x: r.midX, y: r.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var y = r.minY - size.height - 4                 // below
        if y < vf.minY + 4 { y = r.maxY + 4 }            // no room: above
        y = min(max(y, vf.minY + 4), vf.maxY - size.height - 4)
        let x = min(max(r.minX, vf.minX + 4), vf.maxX - size.width - 4)
        return NSPoint(x: x, y: y)
    }

    func hideSoon() {
        guard panel?.isVisible == true, hideWork == nil || hideWork!.isCancelled else { return }
        let w = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.hideWork = nil
                if self?.isMouseInside == false { self?.hide() }
            }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    func hide() {
        hideWork?.cancel(); hideWork = nil
        panel?.orderOut(nil); panel = nil; shownFor = nil
    }
}

/// NSButton with a closure.
private final class ActionButton: NSButton {
    private var handler: (() -> Void)?
    convenience init(title: String, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        controlSize = .small
        handler = action
        target = self
        self.action = #selector(fire)
    }
    @objc private func fire() { handler?() }
}
