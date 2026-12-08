import AppKit
import ApplicationServices

/// Browsers and Electron apps only build their accessibility tree (text fields, positions) when an
/// assistive app asks. Flip their switch once per process so underlines and in-place fixing work.
@MainActor
enum BrowserAccessibility {
    private static var enabledPIDs = Set<pid_t>()

    private static let gecko: Set = ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition",
                                     "org.mozilla.nightly", "app.zen-browser.zen", "net.waterfox.waterfox",
                                     "io.gitlab.librewolf-community"]

    /// Call when this app is in front. Returns true if a switch was flipped just now
    /// (the tree appears after a short moment).
    @discardableResult
    static func enableIfNeeded(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        guard !enabledPIDs.contains(pid) else { return false }
        enabledPIDs.insert(pid)
        enabledPIDs = enabledPIDs.filter { NSRunningApplication(processIdentifier: $0) != nil }
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.5)
        let id = app.bundleIdentifier ?? ""
        // Chromium (Chrome, Edge, Brave, Arc…) and Electron (Slack, Discord, Notion…): no side effects.
        let manual = AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if manual == .success, !gecko.contains(id) { return true }
        // Firefox-family browsers listen to the older switch VoiceOver uses.
        if gecko.contains(id) || isChromium(app) {
            return AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success
        }
        return manual == .success
    }

    private static func isChromium(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        let fw = url.appendingPathComponent("Contents/Frameworks")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
        return items.contains { $0.contains("Chromium") || $0.contains("Chrome Framework") || $0.contains("Electron") }
    }
}
