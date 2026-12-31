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

    /// Version shipped with this app.
    static let version: String = {
        guard let u = bundled?.appendingPathComponent("manifest.json"), let d = try? Data(contentsOf: u),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return "" }
        return m["version"] as? String ?? ""
    }()

    private static var bundled: URL? { Bundle.main.url(forResource: "BrowserExtension", withExtension: nil) }

    /// The extension signed by Mozilla, when this build has it: Firefox installs it for good.
    static var signedForFirefox: URL? { Bundle.main.url(forResource: "GrammarFixer-firefox", withExtension: "xpi") }

    private static var installedFolder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Grammar Fixer/BrowserExtension", isDirectory: true)
    }

    /// The unpacked extension, copied out of the app bundle to Application Support so browser file
    /// pickers can open it (Load unpacked / Load Temporary Add-on).
    static var folder: URL? {
        guard let src = bundled, let dest = installedFolder else { return nil }
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        return (try? fm.copyItem(at: src, to: dest)) != nil ? dest : src
    }

    /// After an app update: put the new extension in the folder browsers loaded it from. The
    /// extension then reloads itself (see background.js).
    static func refreshFolder() {
        guard let dest = installedFolder, FileManager.default.fileExists(atPath: dest.path) else { return }
        _ = folder
    }

    // MARK: Install

    struct Browser: Identifiable {
        let name: String, app: URL, family: Family
        var id: String { app.path }
    }

    /// Browsers on this Mac that can run the extension.
    static var browsers: [Browser] {
        let known: [(String, Family)] = [
            ("com.google.Chrome", .chromium), ("com.microsoft.edgemac", .chromium), ("com.brave.Browser", .chromium),
            ("company.thebrowser.Browser", .chromium), ("com.vivaldi.Vivaldi", .chromium), ("com.operasoftware.Opera", .chromium),
            ("org.mozilla.firefox", .firefox), ("org.mozilla.firefoxdeveloperedition", .firefox), ("app.zen-browser.zen", .firefox),
        ]
        return known.compactMap { id, family in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map {
                Browser(name: $0.deletingPathExtension().lastPathComponent, app: $0, family: family)
            }
        }
    }

    /// As close to one click as the browser allows. Firefox with the signed extension: opens it,
    /// Firefox asks "Add?". Otherwise browsers only accept a folder from the user: open the right
    /// page and the folder next to it.
    static func install(in b: Browser) {
        let config = NSWorkspace.OpenConfiguration()
        if b.family == .firefox, let xpi = signedForFirefox {
            NSWorkspace.shared.open([xpi], withApplicationAt: b.app, configuration: config)
            return
        }
        guard let folder else { return }
        let show = b.family == .firefox ? folder.appendingPathComponent("manifest.json") : folder
        NSWorkspace.shared.activateFileViewerSelecting([show])
        guard let page = URL(string: page(b.family)) else { return }
        NSWorkspace.shared.open([page], withApplicationAt: b.app, configuration: config)
    }

    static func page(_ f: Family) -> String {
        f == .firefox ? "about:debugging#/runtime/this-firefox" : "chrome://extensions"
    }
}
