import AppKit
import CryptoKit
import Security

/// Keeps the app up to date from GitHub Releases. Once a day it asks GitHub for the latest version
/// (nothing about the user or their text is sent), downloads it, checks it, and swaps it in.
///
/// An update signed by the same certificate as this app installs by itself while the Mac is idle:
/// macOS keeps the Accessibility permission. Builds without a stable signature lose that permission
/// on every update, so those wait for the user to click "Install".
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Ready: Sendable {
        let version: String
        let app: URL
        /// Signed like the running app: permission is kept.
        let sameSigner: Bool
    }
    enum State {
        case idle, checking, downloading(String), upToDate, ready(Ready), installing, failed(String)
    }
    struct Failure: LocalizedError, Sendable {
        let text: String
        var errorDescription: String? { text }
    }

    @Published private(set) var state: State = .idle
    /// True while a fix or preview is on screen: don't restart now.
    var isBusy: () -> Bool = { false }

    private var timer: Timer?
    private var lastCheck = Date.distantPast
    private static let repo = "antoniofurioso/grammar-fixer"
    private static let checkEvery: TimeInterval = 24 * 3600
    private static let idleFor: TimeInterval = 60

    static var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }

    var ready: Ready? { if case .ready(let r) = state { return r } else { return nil } }

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func tick() {
        guard Settings.autoUpdate else { return }
        if let r = ready, r.sameSigner, isIdle { install(); return }
        if Date().timeIntervalSince(lastCheck) > Self.checkEvery { check() }
    }

    private var isIdle: Bool {
        let any = CGEventType(rawValue: ~0)!
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) > Self.idleFor
            && !isBusy() && !NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) }
    }

    // MARK: Check and download

    func check() {
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        lastCheck = Date()
        guard Version.isRelease(Self.currentVersion) else {
            state = .failed("This is a development build: it doesn't update itself."); return
        }
        let before = ready
        state = .checking
        Task {
            do {
                guard let r = try await Self.latest(), Version.isNewer(r.version, than: Self.currentVersion) else {
                    state = .upToDate; return
                }
                if let before, before.version == r.version { state = .ready(before); return }
                state = .downloading(r.version)
                let got = try await Self.download(r)
                state = .ready(got)
                if !got.sameSigner {
                    Toast.show("Grammar Fixer \(got.version) is ready: install it from the menu", symbol: "arrow.down.circle.fill", duration: 4)
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    private struct Release: Sendable { let version: String, url: URL, sha256: String }

    /// nil: the release has no app attached (yet).
    private static func latest() async throws -> Release? {
        struct Reply: Decodable {
            struct Asset: Decodable { let name: String, browser_download_url: String, digest: String? }
            let tag_name: String, assets: [Asset]
        }
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 30)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("GrammarFixer", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(text: "Couldn't reach GitHub. Try again later.") }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        let version = reply.tag_name.hasPrefix("v") ? String(reply.tag_name.dropFirst()) : reply.tag_name
        guard Version.isRelease(version), let a = reply.assets.first(where: { $0.name == "GrammarFixer.zip" }) else { return nil }
        guard a.browser_download_url.hasPrefix("https://github.com/\(repo)/releases/download/"),
              let url = URL(string: a.browser_download_url),
              let digest = a.digest, digest.hasPrefix("sha256:")
        else { throw Failure(text: "The release on GitHub looks wrong. Not installing it.") }
        return Release(version: version, url: url, sha256: String(digest.dropFirst("sha256:".count)))
    }

    private static func download(_ r: Release) async throws -> Ready {
        let (tmp, resp) = try await URLSession.shared.download(from: r.url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure(text: "The download failed. Try again later.") }
        let support = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = support.appendingPathComponent("io.github.antoniofurioso.grammarfixer/Update", isDirectory: true)
        let bundleID = Bundle.main.bundleIdentifier
        return try await Task.detached(priority: .utility) {
            let fm = FileManager.default
            defer { try? fm.removeItem(at: tmp) }
            let hash = SHA256.hash(data: try Data(contentsOf: tmp, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
            guard hash == r.sha256.lowercased() else { throw Failure(text: "The download was damaged. Try again later.") }
            try? fm.removeItem(at: dir)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try run("/usr/bin/ditto", ["-x", "-k", tmp.path, dir.path])
            let app = dir.appendingPathComponent("GrammarFixer.app", isDirectory: true)
            guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                  info["CFBundleIdentifier"] as? String == bundleID,
                  info["CFBundleShortVersionString"] as? String == r.version
            else { throw Failure(text: "The update isn't the expected app. Not installing it.") }
            return Ready(version: r.version, app: app, sameSigner: try verify(app))
        }.value
    }

    /// Checks the update's signature. True: signed like the running app. False: neither can tell
    /// (this app has no certificate). Throws if this app has a certificate and the update doesn't match it.
    private nonisolated static func verify(_ app: URL) throws -> Bool {
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess
        else { throw Failure(text: "The update's signature is broken. Not installing it.") }

        var me: SecCode?, mine: SecStaticCode?, info: CFDictionary?, req: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopySigningInformation(mine, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { throw Failure(text: "Couldn't read this app's signature.") }
        let certs = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [Any] ?? []
        if certs.isEmpty { return false } // ad-hoc
        guard SecCodeCopyDesignatedRequirement(mine, [], &req) == errSecSuccess, let req,
              SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
        else { throw Failure(text: "The update is signed by someone else. Not installing it.") }
        return true
    }

    // MARK: Install

    func install() {
        guard let r = ready else { return }
        let target = Bundle.main.bundleURL
        guard target.pathExtension == "app", !target.path.contains("/AppTranslocation/"),
              FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path)
        else { state = .failed("Move Grammar Fixer to the Applications folder, then try again."); return }
        state = .installing
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: r.app)
            if !r.sameSigner, let id = Bundle.main.bundleIdentifier {
                // The old Accessibility grant doesn't match the new signature: clear it, so macOS asks again.
                try? Self.run("/usr/bin/tccutil", ["reset", "Accessibility", id])
            }
            // Start the new version once this one has quit.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
                           String(ProcessInfo.processInfo.processIdentifier), target.path]
            try p.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed("Couldn't install the update: \(error.localizedDescription)")
        }
    }

    private nonisolated static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure(text: "Couldn't unpack the update.") }
    }
}
