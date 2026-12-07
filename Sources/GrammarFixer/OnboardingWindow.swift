import AppKit
import SwiftUI

/// First-launch screen that walks the user through granting Accessibility permission
/// and notices automatically when it's granted.
@MainActor
final class OnboardingWindow {
    private var window: NSWindow?
    private let model = OnboardingModel()

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable],
                             backing: .buffered, defer: false)
            w.title = "Welcome to Grammar Fixer"
            w.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: OnboardingView(model: model) { [weak self] in
                self?.window?.close()
            })
            w.contentView = host
            w.setContentSize(host.fittingSize)
            w.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model.stopPolling()
                    if Accessibility.isTrusted { Settings.hasCompletedOnboarding = true }
                }
            }
            window = w
        }
        model.startPolling()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class OnboardingModel: ObservableObject {
    @Published var granted = Accessibility.isTrusted
    private var timer: Timer?

    func startPolling() {
        timer?.invalidate()
        granted = Accessibility.isTrusted
        guard !granted else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.granted = Accessibility.isTrusted
                if self.granted { self.stopPolling() }
            }
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }
}

private struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "text.badge.checkmark").font(.system(size: 36)).foregroundStyle(.tint)
                VStack(alignment: .leading) {
                    Text("Grammar Fixer").font(.title2.bold())
                    Text("Private, offline grammar fixing in any app.").foregroundStyle(.secondary)
                }
            }

            Text("To read and fix text in other apps, macOS needs you to allow **Accessibility** access. Nothing leaves your Mac.")
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                step(1, "Click **Open System Settings** below.")
                step(2, "Find **GrammarFixer** in the list and turn its switch **on**.")
                step(3, "If macOS asks for your password or Touch ID, confirm.")
                step(4, "Come back here — this window updates by itself.")
            }

            HStack {
                if model.granted {
                    Label("Access granted", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                } else {
                    Label("Waiting for access…", systemImage: "hourglass").foregroundStyle(.orange)
                }
                Spacer()
                if model.granted {
                    Button("Done", action: done).keyboardShortcut(.defaultAction)
                } else {
                    Button("Open System Settings") {
                        Accessibility.registerAndPrompt()
                        Accessibility.openSettings()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }

            Text("Then press **⌥⌘G** in any text field to fix it. You can change the shortcut in Preferences.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 460)
    }

    private func step(_ n: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).").bold().frame(width: 16, alignment: .trailing)
            Text(text)
        }
    }
}
