import AppKit

/// The Grammar Fixer browser extension (`extension/` in the repo, shipped in the app's Resources as
/// `BrowserExtension`). It checks text inside web pages through the local server and draws its own
/// underlines; in browsers that have it, the app doesn't read text through Accessibility while typing.
@MainActor
enum BrowserExtension {
    enum Family: String, CaseIterable { case firefox = "Firefox", chromium = "Chrome / Edge / Brave / Arc" }

    /// Remembered across restarts, so the app doesn't go back to reading the browser before the
    /// extension's first request, or while no text box is in use.
    private static var lastSeen = Settings.browserExtensionSeen
    /// It says hello at every browser start; after this long without a request, assume it was removed.
    private static let installedFor: TimeInterval = 14 * 24 * 3600
    /// Talking to the app right now (it pings every minute while a text box is focused).
    private static let activeFor: TimeInterval = 180

    /// Extension requests carry their extension origin; web pages can't fake it.
    static func family(origin: String?) -> Family? {
        guard let o = origin?.lowercased() else { return nil }
        if o.hasPrefix("moz-extension://") { return .firefox }
        if o.hasPrefix("chrome-extension://") { return .chromium }
        return nil
    }

    static func family(bundleID: String?) -> Family? {
        guard let id = bundleID?.lowercased() else { return nil }
        let firefox: Set = ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
                            "io.gitlab.librewolf-community", "app.zen-browser.zen", "net.waterfox.waterfox"]
        if firefox.contains(id) { return .firefox }
        let chromium = ["com.google.chrome", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.",
                        "com.vivaldi.", "com.operasoftware.", "org.chromium."]
        return chromium.contains { id.hasPrefix($0) } ? .chromium : nil
    }

    static func seen(_ f: Family) {
        lastSeen[f.rawValue] = Date()
        // Requests come on every edit: save at most once an hour.
        if Date().timeIntervalSince(Settings.browserExtensionSeen[f.rawValue] ?? .distantPast) > 3600 {
            Settings.browserExtensionSeen = lastSeen
        }
    }

    private static func seen(_ f: Family, within t: TimeInterval) -> Bool {
        lastSeen[f.rawValue].map { Date().timeIntervalSince($0) < t } ?? false
    }

    /// The extension handles text in this app: leave it alone.
    static func covers(_ bundleID: String?) -> Bool {
        guard Settings.browserExtension, let f = family(bundleID: bundleID) else { return false }
        return seen(f, within: installedFor)
    }

    static var status: String {
        let installed = Family.allCases.filter { seen($0, within: installedFor) }
        if installed.isEmpty { return "Not seen yet: install it, then click in a text box on a web page." }
        return installed.map { "\($0.rawValue): \(seen($0, within: activeFor) ? "active" : "installed, not in use right now")" }
            .joined(separator: "\n")
    }

    /// The unpacked extension, copied out of the app bundle to Application Support so browser file
    /// pickers can open it (Load unpacked / Load Temporary Add-on). Refreshed on each call, so
    /// reloading the extension after an app update picks up the new version.
    static var folder: URL? {
        guard let src = Bundle.main.url(forResource: "BrowserExtension", withExtension: nil),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dest = support.appendingPathComponent("Grammar Fixer/BrowserExtension", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        return (try? fm.copyItem(at: src, to: dest)) != nil ? dest : src
    }
}
