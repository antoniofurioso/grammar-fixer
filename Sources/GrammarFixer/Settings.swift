import Foundation

/// All user preferences (UserDefaults). Post `notifyChanged()` after changing anything.
enum Settings {
    private static let d = UserDefaults.standard
    static let didChange = Notification.Name("GrammarFixerSettingsDidChange")
    static func notifyChanged() { NotificationCenter.default.post(name: didChange, object: nil) }

    private static func bool(_ key: String, default def: Bool) -> Bool {
        d.object(forKey: key) == nil ? def : d.bool(forKey: key)
    }

    static var isPaused: Bool {
        get { d.bool(forKey: "isPaused") }
        set { d.set(newValue, forKey: "isPaused") }
    }

    static var hasCompletedOnboarding: Bool {
        get { d.bool(forKey: "hasCompletedOnboarding") }
        set { d.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    // MARK: Shortcuts

    static var fixShortcut: Shortcut {
        get { shortcut("fixShortcut") ?? .defaultFix }
        set { setShortcut(newValue, "fixShortcut") }
    }

    static var rewriteShortcut: Shortcut {
        get { shortcut("rewriteShortcut") ?? .defaultRewrite }
        set { setShortcut(newValue, "rewriteShortcut") }
    }

    private static func shortcut(_ key: String) -> Shortcut? {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
    }
    private static func setShortcut(_ s: Shortcut, _ key: String) { d.set(try? JSONEncoder().encode(s), forKey: key) }

    // MARK: Behaviour

    /// Show the preview before replacing text (Harper fixes). AI rewrites always preview.
    static var showPreview: Bool {
        get { bool("showPreview", default: true) }
        set { d.set(newValue, forKey: "showPreview") }
    }

    /// Squiggly underlines while typing (native apps and Safari).
    static var liveUnderline: Bool {
        get { bool("liveUnderline", default: true) }
        set { d.set(newValue, forKey: "liveUnderline") }
    }

    /// Look for new versions on GitHub once a day and install them.
    static var autoUpdate: Bool {
        get { bool("autoUpdate", default: true) }
        set { d.set(newValue, forKey: "autoUpdate") }
    }

    // MARK: Engine

    /// Words never flagged (names, brands, Italian/Polish words…).
    static var personalWords: [String] {
        get { d.stringArray(forKey: "personalWords") ?? [] }
        set { d.set(newValue, forKey: "personalWords") }
    }

    /// Harper categories switched off (LintKind keys).
    static var disabledKinds: Set<String> {
        get { Set(d.stringArray(forKey: "disabledKinds") ?? []) }
        set { d.set(Array(newValue).sorted(), forKey: "disabledKinds") }
    }

    // MARK: Extra checkers

    /// Use the built-in LanguageTool English rules (thousands of extra rules).
    static var useLanguageTool: Bool {
        get { bool("useLanguageTool", default: true) }
        set { d.set(newValue, forKey: "useLanguageTool") }
    }

    /// LanguageTool "picky" level: more style and typography suggestions.
    static var pickyMode: Bool {
        get { bool("pickyMode", default: false) }
        set { d.set(newValue, forKey: "pickyMode") }
    }

    /// Ask the local AI model to find mistakes rules can't (real-word errors like "god" for "good").
    static var aiProofread: Bool {
        get { bool("aiProofread", default: true) }
        set { d.set(newValue, forKey: "aiProofread") }
    }

    /// Also run the AI proofreader for live underlines (uses more battery).
    static var aiProofreadLive: Bool {
        get { bool("aiProofreadLive", default: true) }
        set { d.set(newValue, forKey: "aiProofreadLive") }
    }

    // MARK: AI rewrite (Ollama, local)

    static var ollamaURL: String {
        get { d.string(forKey: "ollamaURL") ?? "http://127.0.0.1:11434" }
        set { d.set(newValue, forKey: "ollamaURL") }
    }

    static var ollamaModel: String {
        get { d.string(forKey: "ollamaModel") ?? "" }
        set { d.set(newValue, forKey: "ollamaModel") }
    }

    static var rewriteInstruction: String {
        get { d.string(forKey: "rewriteInstruction") ?? RewriteStyle.clear.instruction }
        set { d.set(newValue, forKey: "rewriteInstruction") }
    }

    // MARK: Dictation (local OpenAI-compatible endpoint for FluidVoice etc.)

    static var dictationServer: Bool {
        get { bool("dictationServer", default: false) }
        set { d.set(newValue, forKey: "dictationServer") }
    }

    /// Answer the Grammar Fixer browser extension (on the same local port).
    static var browserExtension: Bool {
        get { bool("browserExtension", default: true) }
        set { d.set(newValue, forKey: "browserExtension") }
    }

    /// When the browser extension last talked to the app, per browser family (kept across restarts).
    static var browserExtensionSeen: [String: Date] {
        get { d.dictionary(forKey: "browserExtensionSeen") as? [String: Date] ?? [:] }
        set { d.set(newValue, forKey: "browserExtensionSeen") }
    }

    static var dictationPort: UInt16 {
        get { UInt16(clamping: d.object(forKey: "dictationPort") == nil ? 11500 : d.integer(forKey: "dictationPort")) }
        set { d.set(Int(newValue), forKey: "dictationPort") }
    }
}

enum HotkeyID {
    static let fix: UInt32 = 1
    static let rewrite: UInt32 = 2
}

/// Harper rule categories shown in Preferences (LintKind string keys) with friendly names.
enum RuleCategory {
    static let all: [(key: String, name: String, example: String)] = [
        ("Spelling", "Spelling", "recieve → receive"),
        ("Typo", "Typos", "teh → the"),
        ("Grammar", "Grammar", "their is → there is"),
        ("Agreement", "Agreement", "I has → I have"),
        ("Punctuation", "Punctuation", "missing commas, spacing"),
        ("Capitalization", "Capitalization", "sentence starts, proper nouns"),
        ("BoundaryError", "Split / joined words", "alot → a lot"),
        ("WordChoice", "Word choice", "confused words"),
        ("Usage", "Usage", "nonstandard usage"),
        ("Eggcorn", "Eggcorns", "for all intensive purposes"),
        ("Malapropism", "Malapropisms", "wrong similar-sounding word"),
        ("Redundancy", "Redundancy", "ATM machine"),
        ("Repetition", "Repeated words", "the the"),
        ("WordOrder", "Word order", "no longer I → I no longer"),
        ("Style", "Style", "wordy or awkward phrasing"),
        ("Readability", "Readability", "very long sentences"),
        ("Enhancement", "Enhancements", "optional improvements"),
        ("Formatting", "Formatting", "spaces, dashes"),
        ("Nonstandard", "Nonstandard", "informal forms"),
        ("Regionalism", "Regionalisms", "dialect-specific words"),
        ("Miscellaneous", "Other", "everything else"),
        ("AI", "AI-found mistakes", "god → good (local AI model)"),
    ]
}
