import AppKit
import SwiftUI

/// Preferences. Step 2: hotkey only. Step 6 adds preview, login item, dictionary, rule toggles.
@MainActor
final class PreferencesWindow {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = "Grammar Fixer Preferences"
            w.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: PreferencesView())
            w.contentView = host
            w.setContentSize(host.fittingSize)
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct PreferencesView: View {
    var body: some View {
        Form {
            LabeledContent("Fix grammar:") { ShortcutRecorder() }
            Text("Click the box, then press the new key combination (must include ⌘ or ⌃). Esc cancels.")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .frame(width: 440)
    }
}

/// Click-to-record shortcut field.
struct ShortcutRecorder: View {
    @State private var shortcut = Settings.fixShortcut
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack {
            Button(action: toggle) {
                Text(recording ? "Press shortcut…" : shortcut.displayString)
                    .frame(minWidth: 120)
            }
            if shortcut != .defaultFix && !recording {
                Button("Reset") { shortcut = .defaultFix; Settings.fixShortcut = .defaultFix; Settings.notifyChanged() }
            }
        }
        .onDisappear(perform: stop)
        // Closing the window or switching apps ends recording, so keys are never left swallowed.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private func toggle() { recording ? stop() : start() }

    private func start() {
        recording = true
        // Release the current hotkey so pressing it records instead of firing.
        HotkeyCenter.shared.isRecording = true
        HotkeyCenter.shared.unregister(id: HotkeyID.fix)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { stop(); return nil } // Esc
            if let s = Shortcut(event: e) { save(s); return nil }
            NSSound.beep()
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if recording {
            recording = false
            HotkeyCenter.shared.isRecording = false
            Settings.notifyChanged() // AppDelegate re-registers the (possibly new) shortcut.
        }
    }

    private func save(_ s: Shortcut) {
        // Only keep it if macOS accepts it (not already taken by another app).
        guard HotkeyCenter.shared.isAvailable(s) else {
            NSSound.beep()
            Toast.show("\(s.displayString) is used by another app", symbol: "exclamationmark.triangle.fill", duration: 2.5)
            return
        }
        shortcut = s
        Settings.fixShortcut = s
        stop()
    }
}
