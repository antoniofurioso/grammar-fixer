import AppKit

/// The Grammar Fixer browser extension (`extension/` in the repo, shipped in the app's Resources as
/// `BrowserExtension`). It checks text inside web pages through the local server and draws its own
/// underlines; the Accessibility underlines stand aside in browsers where it was seen recently.
@MainActor
enum BrowserExtension {
    enum Family: String, CaseIterable { case firefox = "Firefox", chromium = "Chrome / Edge / Brave / Arc" }

    private static var lastSeen: [Family: Date] = [:]
    /// The extension checks on every edit; after this long without a request, assume it's gone.
    private static let window: TimeInterval = 180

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
                            "io.gitlab.librewolf-community", "app.zen-browser.zen"]
        if firefox.contains(id) { return .firefox }
        let chromium = ["com.google.chrome", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.",
                        "com.vivaldi.", "com.operasoftware.", "org.chromium."]
        return chromium.contains { id.hasPrefix($0) } ? .chromium : nil
    }

    static func seen(_ f: Family) { lastSeen[f] = Date() }

    /// The extension handles text in this app now.
    static func covers(_ bundleID: String?) -> Bool {
        guard Settings.browserExtension, let f = family(bundleID: bundleID), let t = lastSeen[f] else { return false }
        return Date().timeIntervalSince(t) < window
    }

    static var status: String {
        let active = Family.allCases.filter { f in lastSeen[f].map { Date().timeIntervalSince($0) < window } ?? false }
        return active.isEmpty ? "Not seen yet: install it, then click in a text box on a web page."
            : "Active in " + active.map(\.rawValue).joined(separator: ", ")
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
