import AppKit

/// Method B: read/write text through copy & paste, for apps whose text the Accessibility API
/// can't reach (Chrome, Google Docs, Electron apps…). The user's clipboard is always restored.
@MainActor
enum ClipboardText {
    struct Copied {
        let plain: String
        let html: String?
        let rtf: Data?
        /// True if we pressed ⌘A because nothing was selected.
        let didSelectAll: Bool
    }

    /// Full copy of the pasteboard (every item, every type) so it can be put back exactly.
    struct Snapshot {
        fileprivate let items: [[NSPasteboard.PasteboardType: Data]]

        static func take() -> Snapshot {
            let items = NSPasteboard.general.pasteboardItems?.map { item in
                Dictionary(uniqueKeysWithValues: item.types.compactMap { t in item.data(forType: t).map { (t, $0) } })
            } ?? []
            return Snapshot(items: items)
        }

        @MainActor func restore() {
            let pb = NSPasteboard.general
            pb.clearContents()
            guard !items.isEmpty else { return }
            pb.writeObjects(items.enumerated().map { i, dict in
                let it = NSPasteboardItem()
                for (t, d) in dict { it.setData(d, forType: t) }
                // Don't let clipboard managers record the restore as a new entry.
                if i == 0, dict[ClipboardText.transient] == nil { it.setString("", forType: ClipboardText.transient) }
                return it
            })
        }
    }

    /// Marks our temporary clipboard content so clipboard managers ignore it (nspasteboard.org).
    nonisolated fileprivate static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Copies the selection; if nothing is selected (and `selectAllIfEmpty`), selects all first.
    /// `knownHasSelection`: pass true/false if the caller already knows, nil to detect it.
    static func copySelection(selectAllIfEmpty: Bool, knownHasSelection: Bool? = nil) async -> Copied? {
        let pb = NSPasteboard.general
        var didSelectAll = false

        if knownHasSelection == false, selectAllIfEmpty {
            Keystrokes.selectAll()
            didSelectAll = true
            try? await Task.sleep(nanoseconds: 80_000_000)
        }

        if let c = await copyOnce(pb) { return make(c, didSelectAll) }
        // ⌘C copied nothing → nothing selected.
        guard selectAllIfEmpty, !didSelectAll else { return nil }
        Keystrokes.selectAll()
        try? await Task.sleep(nanoseconds: 80_000_000)
        guard let c = await copyOnce(pb) else { return nil }
        return make(c, true)
    }

    private static func make(_ pb: (String, String?, Data?), _ selectAll: Bool) -> Copied {
        Copied(plain: pb.0, html: pb.1, rtf: pb.2, didSelectAll: selectAll)
    }

    /// Clears the pasteboard, presses ⌘C and waits for new content (up to ~0.6 s).
    private static func copyOnce(_ pb: NSPasteboard) async -> (String, String?, Data?)? {
        pb.clearContents()
        pb.setString("", forType: transient)
        let before = pb.changeCount
        Keystrokes.copy()
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if pb.changeCount != before, let s = pb.string(forType: .string), !s.isEmpty {
                // Some apps write types one after another: wait until the pasteboard settles.
                var count = pb.changeCount
                for _ in 0..<5 {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    if pb.changeCount == count { break }
                    count = pb.changeCount
                }
                return (pb.string(forType: .string) ?? s, pb.string(forType: .html), pb.data(forType: .rtf))
            }
        }
        return nil
    }

    /// Puts `plain` (and optional rich versions) on the clipboard, presses ⌘V and waits `settle`
    /// seconds for the app to read it. Returns the pasteboard change count of our write: if it
    /// differs afterwards the user copied something meanwhile and the restore must be skipped.
    @discardableResult
    static func paste(plain: String, rtf: Data?, html: String?, settle: TimeInterval) async -> Int {
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setString(plain, forType: .string)
        if let rtf { item.setData(rtf, forType: .rtf) }
        if let html { item.setString(html, forType: .html) }
        item.setString("", forType: transient)
        item.setString("", forType: concealed)
        pb.writeObjects([item])
        let ours = pb.changeCount
        Keystrokes.paste()
        // Apps read the pasteboard asynchronously (web apps especially): give them time
        // before the caller restores the user's clipboard.
        try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
        return ours
    }
}
