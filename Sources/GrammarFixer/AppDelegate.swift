import AppKit
import HarperKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let onboarding = OnboardingWindow()
    private let preferences = PreferencesWindow()
    private var pauseItem: NSMenuItem!
    private var fixItem: NSMenuItem!
    private var rewriteItem: NSMenuItem!
    private var restoreItem: NSMenuItem!
    private var underlineItem: NSMenuItem!
    private var updateItem: NSMenuItem!

    private var harper: Harper?
    private var fixController: FixController?
    private var live: LiveChecker?
    private var dictation: DictationServer?
    private var appliedWords: [String]?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Load the built-in rule engine in the background so the first check is instant.
        Task.detached(priority: .utility) { Rules.warmUp() }
        if let h = Harper(dialect: .american) {
            harper = h
            let engine = CheckEngine(harper: h)
            fixController = FixController(engine: engine)
            live = LiveChecker(engine: engine)
            let addWord: (String) -> Void = { word in
                var w = Settings.personalWords
                if !w.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { w.append(word) }
                Settings.personalWords = w
                Settings.notifyChanged()
                Toast.show("Added “\(word)” to your dictionary", symbol: "book.fill")
            }
            live?.onAddWord = addWord
            dictation = DictationServer(engine: engine)
            dictation?.onAddWord = addWord
            preferences.dictationStatus = { [weak self] in self?.dictation?.status ?? "Off" }
        }
        setUpMenu()

        NotificationCenter.default.addObserver(forName: Settings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applySettings() }
        }
        applySettings()
        BrowserExtension.refreshFolder()
        Updater.shared.isBusy = { [weak self] in self?.fixController?.busy == true }
        Updater.shared.start()

        if !Accessibility.isTrusted || !Settings.hasCompletedOnboarding {
            onboarding.show()
        }
    }

    /// grammarfixer://fix and grammarfixer://rewrite (for Shortcuts, dictation apps, scripts).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "grammarfixer" {
            switch url.host {
            case "fix": run(.fix, forcePreview: true)
            case "rewrite": run(.rewrite, forcePreview: true)
            case "restore": restoreLast()
            default: break
            }
        }
    }

    // MARK: Settings → engine, hotkeys, features

    private func applySettings() {
        if let harper {
            let words = Settings.personalWords
            if words != appliedWords { harper.setPersonalWords(words); appliedWords = words }
            let disabled = Settings.disabledKinds
            for c in RuleCategory.all { harper.setKind(c.key, enabled: !disabled.contains(c.key)) }
            live?.invalidate()
        }
        updateMenuAndHotkeys()
        live?.setEnabled(Settings.liveUnderline && !Settings.isPaused)
        dictation?.setEnabled(dictation: Settings.dictationServer, browserExtension: Settings.browserExtension,
                              port: Settings.dictationPort)
    }

    // MARK: Menu

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        fixItem = NSMenuItem(title: "Fix now", action: #selector(fixNow), keyEquivalent: "")
        rewriteItem = NSMenuItem(title: "AI rewrite", action: #selector(rewriteNow), keyEquivalent: "")
        restoreItem = NSMenuItem(title: "Restore last", action: #selector(restoreLast), keyEquivalent: "")
        underlineItem = NSMenuItem(title: "Underline while typing", action: #selector(toggleUnderline), keyEquivalent: "")
        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
        updateItem = NSMenuItem(title: "", action: #selector(installUpdate), keyEquivalent: "")
        updateItem.isHidden = true
        menu.addItem(updateItem)
        for item in [fixItem!, rewriteItem!, restoreItem!] { menu.addItem(item) }
        menu.addItem(.separator())
        menu.addItem(underlineItem)
        menu.addItem(pauseItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Preferences…", action: #selector(openPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Accessibility Setup…", action: #selector(openOnboarding), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Grammar Fixer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        restoreItem.isEnabled = fixController?.canRestore == true
        let update = Updater.shared.ready
        updateItem.isHidden = update == nil
        updateItem.title = "Install update \(update?.version ?? "")…"
    }

    private func updateMenuAndHotkeys() {
        let paused = Settings.isPaused
        pauseItem.title = paused ? "Resume" : "Pause"
        underlineItem.state = Settings.liveUnderline ? .on : .off
        fixItem.isEnabled = !paused
        rewriteItem.isEnabled = !paused
        show(Settings.fixShortcut, on: fixItem)
        show(Settings.rewriteShortcut, on: rewriteItem)

        let hk = HotkeyCenter.shared
        if paused {
            hk.unregister(id: HotkeyID.fix)
            hk.unregister(id: HotkeyID.rewrite)
        } else if !hk.isRecording {
            for (id, s, action) in [(HotkeyID.fix, Settings.fixShortcut, fixNow as () -> Void),
                                    (HotkeyID.rewrite, Settings.rewriteShortcut, rewriteNow as () -> Void)] {
                if !hk.register(id: id, s, action: action) {
                    Toast.show("Shortcut \(s.displayString) is used by another app", symbol: "exclamationmark.triangle.fill", duration: 3)
                }
            }
        }
        let img = NSImage(systemSymbolName: paused ? "pause.circle" : "text.badge.checkmark",
                          accessibilityDescription: "Grammar Fixer")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    private func show(_ s: Shortcut, on item: NSMenuItem) {
        item.keyEquivalent = s.keyLabel.count == 1 ? s.keyLabel.lowercased() : ""
        item.keyEquivalentModifierMask = s.modifierFlags
    }

    @objc private func togglePause() {
        Settings.isPaused.toggle()
        applySettings()
    }

    @objc private func toggleUnderline() {
        Settings.liveUnderline.toggle()
        Settings.notifyChanged()
    }

    @objc private func installUpdate() { Updater.shared.install() }
    @objc private func openPreferences() { preferences.show() }
    @objc private func openOnboarding() { onboarding.show() }

    // MARK: Actions

    @objc func fixNow() { run(.fix) }
    @objc func rewriteNow() { run(.rewrite) }

    @objc func restoreLast() {
        guard let fixController else { return }
        Task { await fixController.restoreLast() }
    }

    private func run(_ kind: FixController.Kind, forcePreview: Bool = false) {
        guard !Settings.isPaused else { return }
        guard Accessibility.isTrusted else { onboarding.show(); return }
        guard let fixController else {
            Toast.show("Grammar engine failed to load", symbol: "exclamationmark.triangle.fill"); return
        }
        Task { await fixController.run(kind, forcePreview: forcePreview) }
    }
}
