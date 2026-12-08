import Foundation
import HarperKit

/// One replacement: `range` (UTF-16, relative to the text that was analysed) becomes `replacement`.
struct TextEdit: Equatable, Sendable {
    var range: NSRange
    var replacement: String
    var message: String = ""

    func shifted(by offset: Int) -> TextEdit {
        TextEdit(range: NSRange(location: range.location + offset, length: range.length),
                 replacement: replacement, message: message)
    }
}

extension Array where Element == TextEdit {
    /// Sorted by position, in bounds of a text of `length` UTF-16 units, with overlaps removed
    /// (first one wins). Everything that applies edits should go through this.
    func sanitized(length: Int) -> [TextEdit] {
        var out: [TextEdit] = []
        var end = 0
        for e in sorted(by: { ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length) }) {
            let r = e.range
            guard r.location >= 0, r.length >= 0, r.location + r.length <= length, r.location >= end,
                  !(r.length == 0 && out.last.map { $0.range.location == r.location } == true)
            else { continue }
            out.append(e)
            end = r.location + r.length
        }
        return out
    }

    /// Applies non-overlapping edits to `text` (back to front so ranges stay valid).
    func applied(to text: String) -> String {
        let s = NSMutableString(string: text)
        for e in sanitized(length: s.length).reversed() {
            s.replaceCharacters(in: e.range, with: e.replacement)
        }
        return s as String
    }
}

/// Something that proposes edits to text. Harper "fix all" today; V2 adds a local-AI
/// "Rewrite" (e.g. Ollama) that returns one edit spanning the whole text.
protocol TextTransformer: Sendable {
    var name: String { get }
    /// nil = engine error. Empty = nothing to fix.
    func edits(for text: String) async -> [TextEdit]?
}

struct HarperFixer: TextTransformer {
    let harper: Harper
    var name: String { "Fix grammar" }

    func edits(for text: String) async -> [TextEdit]? {
        // Harper is synchronous and can take a while on long text: keep it off the main thread.
        await Task.detached(priority: .userInitiated) { () -> [TextEdit]? in
            guard let lints = harper.lint(text) else { return nil }
            return lints.compactMap { l -> TextEdit? in
                guard let s = l.suggestion else { return nil }
                return TextEdit(range: l.range, replacement: s, message: l.message)
            }.sanitized(length: (text as NSString).length)
        }.value
    }
}
