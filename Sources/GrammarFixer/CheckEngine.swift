import Foundation
import HarperKit

/// One problem found in a text. `range` is UTF-16 (NSString / Accessibility API).
struct Issue: Sendable, Equatable {
    enum Source: String, Sendable { case harper = "Harper", languageTool = "LanguageTool", ai = "AI" }
    var range: NSRange
    var message: String
    var suggestion: String?
    /// Category key (see `RuleCategory`), used for colours and the Rules preferences.
    var kind: String
    var source: Source
}

/// Combines every offline checker:
/// - Harper: instant, built in.
/// - LanguageTool: thousands of rules, if its local server runs (brew install languagetool).
/// - AI proofread: a local Ollama model catches real-word mistakes ("god" → "good").
/// Overlapping findings are merged (LanguageTool > Harper > AI); dictionary and rule switches apply to all.
final class CheckEngine: @unchecked Sendable {
    struct Options: Sendable {
        var languageTool: Bool
        var languageToolURL: String
        var picky: Bool
        var ai: Bool
        var ollamaURL: String
        var ollamaModel: String
        var disabledKinds: Set<String>
        var personalWords: Set<String> // lowercased

        @MainActor static func current(ai: Bool) -> Options {
            Options(languageTool: Settings.useLanguageTool, languageToolURL: Settings.languageToolURL,
                    picky: Settings.pickyMode, ai: ai && Settings.aiProofread && !Settings.ollamaModel.isEmpty,
                    ollamaURL: Settings.ollamaURL, ollamaModel: Settings.ollamaModel,
                    disabledKinds: Settings.disabledKinds,
                    personalWords: Set(Settings.personalWords.map { $0.lowercased() }))
        }
    }

    let harper: Harper
    /// Last LanguageTool status, for Preferences.
    private(set) var languageToolReachable: Bool?

    init(harper: Harper) { self.harper = harper }

    /// nil only if Harper itself failed.
    func check(_ text: String, _ o: Options) async -> [Issue]? {
        guard let lints = await Task.detached(priority: .userInitiated, operation: { [harper] in harper.lint(text) }).value
        else { return nil }
        let len = (text as NSString).length
        let harperIssues = lints.map {
            Issue(range: $0.range, message: $0.message, suggestion: $0.suggestion, kind: $0.kind, source: .harper)
        }
        async let lt: [Issue] = o.languageTool ? languageTool(text, o) : []
        async let ai: [Issue] = o.ai ? aiProofread(text, o) : []
        let ltIssues = await lt, aiIssues = await ai

        var all = ltIssues + harperIssues + aiIssues
        all = all.filter { i in
            guard i.range.location >= 0, NSMaxRange(i.range) <= len, !o.disabledKinds.contains(i.kind) else { return false }
            if ["Spelling", "Typo"].contains(i.kind) || i.source == .ai {
                let word = (text as NSString).substring(with: i.range).lowercased()
                if o.personalWords.contains(word) { return false }
            }
            if let s = i.suggestion, s == (text as NSString).substring(with: i.range) { return false }
            return true
        }
        return Self.merge(all)
    }

    /// Keeps the first issue of any overlapping group (input order = priority), sorted by position.
    static func merge(_ issues: [Issue]) -> [Issue] {
        var kept: [Issue] = []
        for i in issues {
            let overlaps = kept.contains { k in
                NSIntersectionRange(k.range, i.range).length > 0
                    || (i.range.length == 0 && k.range.location == i.range.location)
                    || (k.range.length == 0 && i.range.location == k.range.location)
            }
            if !overlaps { kept.append(i) }
        }
        return kept.sorted { $0.range.location < $1.range.location }
    }

    // MARK: Fix all (iterative)

    /// Corrected text, using the strategy that scored best on our benchmark (89% vs 81%):
    /// 1. AI first, but only small local fixes (1–2 words): its rephrasings are thrown away.
    /// 2. Then the rules, one fix per sentence, re-check, repeat. Rule engines often propose
    ///    *alternative* fixes for one mistake ("This→These", "apples→apple", "is→are"):
    ///    applying all at once would make it worse.
    func fixAll(_ text: String, _ o: Options) async -> (fixed: String, messages: [String])? {
        var current = text
        var messages: [String] = []
        if o.ai {
            let ai = await aiProofread(current, o).filter { !o.disabledKinds.contains($0.kind) }
            let edits = ai.compactMap { i in i.suggestion.map { TextEdit(range: i.range, replacement: $0, message: i.message) } }
            if !edits.isEmpty {
                messages += edits.map(\.message)
                current = edits.sanitized(length: (current as NSString).length).applied(to: current)
            }
        }
        var rules = o
        rules.ai = false
        for pass in 0..<6 {
            guard let issues = await check(current, rules) else { return pass == 0 && !o.ai ? nil : (current, messages) }
            let edits = Self.firstPerSentence(issues.filter { $0.suggestion != nil }, in: current)
            if edits.isEmpty { break }
            messages += edits.map(\.message)
            current = edits.map { TextEdit(range: $0.range, replacement: $0.suggestion!, message: $0.message) }
                .sanitized(length: (current as NSString).length).applied(to: current)
        }
        return (current, messages)
    }

    /// One issue per sentence (the first), so alternatives for the same mistake don't stack up.
    static func firstPerSentence(_ issues: [Issue], in text: String) -> [Issue] {
        let ns = text as NSString
        var seenSentences = Set<Int>()
        var out: [Issue] = []
        for i in issues.sorted(by: { $0.range.location < $1.range.location }) {
            // Sentence = index of the last ". ", "! ", "? " or newline before the issue.
            var start = i.range.location
            while start > 0 {
                let c = ns.character(at: start - 1)
                if c == 10 { break }
                if start >= 2, [46, 33, 63].contains(ns.character(at: start - 2)), c == 32 { break }
                start -= 1
            }
            if seenSentences.insert(start).inserted { out.append(i) }
        }
        return out
    }

    // MARK: LanguageTool (local server)

    private static let ltSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        return URLSession(configuration: c, delegate: OllamaRewriter.NoRedirectDelegate(), delegateQueue: nil)
    }()

    private func languageTool(_ text: String, _ o: Options) async -> [Issue] {
        guard let url = URL(string: o.languageToolURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v2/check"),
              OllamaRewriter.isLocal(url) else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "text", value: text), URLQueryItem(name: "language", value: "en-US")]
        if o.picky { form.queryItems?.append(URLQueryItem(name: "level", value: "picky")) }
        req.httpBody = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        guard let (data, resp) = try? await Self.ltSession.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let matches = json["matches"] as? [[String: Any]]
        else { languageToolReachable = false; return [] }
        languageToolReachable = true
        return matches.compactMap { m in
            guard let off = m["offset"] as? Int, let l = m["length"] as? Int,
                  let rule = m["rule"] as? [String: Any] else { return nil }
            let cat = (rule["category"] as? [String: Any])?["id"] as? String ?? ""
            let issueType = rule["issueType"] as? String ?? ""
            let reps = (m["replacements"] as? [[String: Any]])?.compactMap { $0["value"] as? String } ?? []
            let msg = (m["shortMessage"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (m["message"] as? String ?? "")
            return Issue(range: NSRange(location: off, length: l), message: m["message"] as? String ?? msg,
                         suggestion: reps.first, kind: Self.kind(category: cat, issueType: issueType),
                         source: .languageTool)
        }
    }

    /// LanguageTool category → our rule categories.
    static func kind(category: String, issueType: String) -> String {
        switch category {
        case "TYPOS": "Spelling"
        case "GRAMMAR": "Grammar"
        case "PUNCTUATION": "Punctuation"
        case "CASING": "Capitalization"
        case "CONFUSED_WORDS", "SEMANTICS": "WordChoice"
        case "COLLOCATIONS", "NONSTANDARD_PHRASES": "Usage"
        case "REDUNDANCY": "Redundancy"
        case "STYLE", "PLAIN_ENGLISH", "WIKIPEDIA": "Style"
        case "TYPOGRAPHY": "Formatting"
        case "COMPOUNDING": "BoundaryError"
        case "REPETITIONS", "REPETITIONS_STYLE": "Repetition"
        case "REGIONALISMS", "AMERICAN_ENGLISH", "BRITISH_ENGLISH": "Regionalism"
        default: issueType == "misspelling" ? "Spelling" : "Miscellaneous"
        }
    }

    // MARK: AI proofread (local Ollama)

    private func aiProofread(_ text: String, _ o: Options) async -> [Issue] {
        guard (text as NSString).length <= 3000 else { return [] }
        let ai = OllamaRewriter(baseURL: o.ollamaURL, model: o.ollamaModel, instruction: OllamaRewriter.proofreadInstruction)
        guard case .success(let fixed) = await ai.rewrite(text, timeout: 25) else { return [] }
        // Only small, local corrections count (benchmark-tuned): at most 2 words replaced by at most 3,
        // or a single inserted word. Anything bigger is the model rephrasing: rejected.
        return WordDiff.edits(from: text, to: fixed).compactMap { e in
            let orig = (text as NSString).substring(with: e.range)
            let words = { (s: String) in s.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).count }
            let o = words(orig), n = words(e.replacement)
            guard o <= 2, n <= 3, !(o == 0 && n > 1),
                  !(orig.isEmpty && e.replacement.trimmingCharacters(in: .whitespaces).isEmpty)
            else { return nil }
            let msg = orig.isEmpty ? "AI: something seems missing here." : "AI: did you mean “\(e.replacement)”?"
            return Issue(range: e.range, message: msg, suggestion: e.replacement, kind: "AI", source: .ai)
        }
    }

    /// Is the LanguageTool server answering? (for Preferences)
    static func languageToolStatus(_ base: String) async -> Bool {
        guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v2/languages"),
              OllamaRewriter.isLocal(url),
              let (_, r) = try? await ltSession.data(from: url) else { return false }
        return (r as? HTTPURLResponse)?.statusCode == 200
    }
}

/// Fix-all transformer over the combined engine.
struct EngineFixer: TextTransformer {
    let engine: CheckEngine
    let options: CheckEngine.Options
    var name: String { "Fix grammar" }

    func edits(for text: String) async -> [TextEdit]? {
        guard let r = await engine.fixAll(text, options) else { return nil }
        // Minimal edits against the original (keeps formatting when applied in place).
        let edits = WordDiff.edits(from: text, to: r.fixed)
        let note = Array(Set(r.messages.filter { !$0.isEmpty })).sorted()
        return edits.enumerated().map { n, e in
            TextEdit(range: e.range, replacement: e.replacement, message: n < note.count ? note[n] : "")
        }
    }
}
