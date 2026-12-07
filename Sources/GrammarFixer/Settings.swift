import Foundation

enum Settings {
    private static let d = UserDefaults.standard
    static let didChange = Notification.Name("GrammarFixerSettingsDidChange")
    static func notifyChanged() { NotificationCenter.default.post(name: didChange, object: nil) }

    static var isPaused: Bool {
        get { d.bool(forKey: "isPaused") }
        set { d.set(newValue, forKey: "isPaused") }
    }

    static var hasCompletedOnboarding: Bool {
        get { d.bool(forKey: "hasCompletedOnboarding") }
        set { d.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    /// Default ⌥⌘G.
    static var fixShortcut: Shortcut {
        get {
            guard let data = d.data(forKey: "fixShortcut"),
                  let s = try? JSONDecoder().decode(Shortcut.self, from: data) else { return .defaultFix }
            return s
        }
        set {
            d.set(try? JSONEncoder().encode(newValue), forKey: "fixShortcut")
        }
    }
    // V2: static var rewriteShortcut: Shortcut?
}

enum HotkeyID {
    static let fix: UInt32 = 1
    // V2: static let rewrite: UInt32 = 2
}
