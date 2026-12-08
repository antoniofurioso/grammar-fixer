import AppKit

/// Applies plain-text edits to copied rich text (HTML/RTF) so pasting back keeps bold, links,
/// headings… Returns nil when that can't be done safely; the caller then decides what to do.
@MainActor
enum RichText {
    struct Result {
        let rtf: Data?
        let html: String?
        /// Edits that couldn't be placed (e.g. whitespace-only changes in HTML).
        var skipped = 0
    }

    enum Problem: Error { case hasAttachments, textMismatch, exportFailed }

    static func apply(_ edits: [TextEdit], copied: ClipboardText.Copied) -> Swift.Result<Result, Problem>? {
        guard copied.html != nil || copied.rtf != nil else { return nil } // plain text only: nothing to keep

        // Best: patch the app's own HTML in place (every tag kept as the app wrote it).
        if let html = copied.html {
            if html.range(of: "<img", options: .caseInsensitive) != nil { return .failure(.hasAttachments) }
            if let patched = HTMLPatch.apply(edits, plain: copied.plain, html: html) {
                return .success(Result(rtf: nil, html: patched.html, skipped: patched.skipped))
            }
        }
        // Next: edit the RTF as an attributed string (Mac apps).
        guard copied.rtf != nil, let attr = load(copied) else { return .failure(.textMismatch) }
        let m = NSMutableAttributedString(attributedString: attr)

        // Images, drawings, chips… would be lost when pasting back.
        var hasAttachment = false
        m.enumerateAttribute(.attachment, in: NSRange(location: 0, length: m.length)) { v, _, stop in
            if v != nil { hasAttachment = true; stop.pointee = true }
        }
        if hasAttachment || m.string.contains("\u{FFFC}") { return .failure(.hasAttachments) }

        // Edits were computed on the plain text; only proceed if the rich text reads the same.
        guard normalize(m.string) == normalize(copied.plain) else { return .failure(.textMismatch) }
        let offset = leadingOffset(rich: m.string, plain: copied.plain)
        let plainNS = copied.plain as NSString
        for e in edits.sorted(by: { $0.range.location > $1.range.location }) {
            let r = NSRange(location: e.range.location + offset, length: e.range.length)
            // The exact original words must be there, or offsets drifted (e.g. different newlines).
            guard r.location >= 0, r.location + r.length <= m.length,
                  (m.string as NSString).substring(with: r) == plainNS.substring(with: e.range)
            else { return .failure(.textMismatch) }
            m.replaceCharacters(in: r, with: e.replacement) // keeps attributes of the replaced run
        }

        let full = NSRange(location: 0, length: m.length)
        guard let rtf = try? m.data(from: full, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        else { return .failure(.exportFailed) }
        return .success(Result(rtf: rtf, html: nil))
    }

    private static func load(_ c: ClipboardText.Copied) -> NSAttributedString? {
        guard let rtf = c.rtf else { return nil }
        return try? NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                       documentAttributes: nil)
    }

    /// Converters often add a trailing newline and normalise non-breaking spaces.
    private static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// UTF-16 offset of the plain text's first character inside the rich text's string.
    private static func leadingOffset(rich: String, plain: String) -> Int {
        let r = rich as NSString, p = plain as NSString
        let rLead = r.length - (rich.drop(while: { $0.isWhitespace }) as Substring).utf16.count
        let pLead = p.length - (plain.drop(while: { $0.isWhitespace }) as Substring).utf16.count
        return rLead - pLead
    }
}
