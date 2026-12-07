import AppKit
import HarperKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let onboarding = OnboardingWindow()
    private let preferences = PreferencesWindow()
    private var pauseItem: NSMenuItem!
    private var fixItem: NSMenuItem!
    private var fixer: TextTransformer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let harper = Harper(dialect: .american) { fixer = HarperFixer(harper: harper) }
        setUpMenu()

        NotificationCenter.default.addObserver(forName: Settings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePauseState() }
        }

        if !Accessibility.isTrusted || !Settings.hasCompletedOnboarding {
            onboarding.show()
        }
    }

    // MARK: Menu

    private func setUpMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon()

        let menu = NSMenu()
        fixItem = NSMenuItem(title: "Fix now", action: #selector(fixNow), keyEquivalent: "")
        menu.addItem(fixItem)
        menu.addItem(.separator())
        pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "")
        menu.addItem(pauseItem)
        menu.addItem(NSMenuItem(title: "Preferences…", action: #selector(openPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Accessibility Setup…", action: #selector(openOnboarding), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Grammar Fixer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
        updatePauseState()
    }

    private func updateIcon() {
        let name = Settings.isPaused ? "pause.circle" : "text.badge.checkmark"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Grammar Fixer")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    private func updatePauseState() {
        pauseItem.title = Settings.isPaused ? "Resume" : "Pause"
        fixItem.isEnabled = !Settings.isPaused
        let shortcut = Settings.fixShortcut
        fixItem.keyEquivalent = shortcut.keyLabel.count == 1 ? shortcut.keyLabel.lowercased() : ""
        fixItem.keyEquivalentModifierMask = shortcut.modifierFlags
        if Settings.isPaused {
            HotkeyCenter.shared.unregister(id: HotkeyID.fix)
        } else if HotkeyCenter.shared.isRecording {
            // Preferences is capturing a new shortcut; it re-notifies when done.
        } else if !HotkeyCenter.shared.register(id: HotkeyID.fix, shortcut, action: { [weak self] in self?.fixNow() }) {
            Toast.show("Shortcut \(shortcut.displayString) is used by another app", symbol: "exclamationmark.triangle.fill", duration: 3)
        }
        updateIcon()
    }

    @objc private func togglePause() {
        Settings.isPaused.toggle()
        updatePauseState()
    }

    @objc private func openPreferences() { preferences.show() }
    @objc private func openOnboarding() { onboarding.show() }

    // MARK: Fix

    @objc func fixNow() {
        guard !Settings.isPaused else { return }
        guard Accessibility.isTrusted else {
            onboarding.show()
            return
        }
        guard fixer != nil else {
            Toast.show("Grammar engine failed to load", symbol: "exclamationmark.triangle.fill")
            return
        }
        // Step 3 replaces this with: read focused text (AX) → fix → write back.
        Toast.show("Hotkey works ✓ (fixing arrives in step 3)", symbol: "keyboard")
    }
}
