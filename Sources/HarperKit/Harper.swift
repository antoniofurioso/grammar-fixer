import CHarper
import Foundation

/// One grammar issue. `range` is in UTF-16 units (works with NSString / NSRange / AX API).
public struct HarperLint: Decodable, Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let message: String
    public let suggestion: String?
    public let kind: String

    public var range: NSRange { NSRange(location: start, length: end - start) }
}

public enum HarperDialect: UInt8, Sendable {
    case american = 0, british, canadian, australian, indian
}

/// Swift wrapper around the Rust harper-ffi engine. Thread-safe (Rust side locks).
public final class Harper: @unchecked Sendable {
    private let handle: OpaquePointer

    public init?(dialect: HarperDialect = .american) {
        guard let h = harper_engine_new(dialect.rawValue) else { return nil }
        handle = h
    }

    deinit { harper_engine_free(handle) }

    public static var coreVersion: String { String(cString: harper_core_version()) }

    /// Issues in `text`, or nil on engine error / unsupported input (text containing NUL).
    /// Call off the main thread for long texts.
    public func lint(_ text: String) -> [HarperLint]? {
        guard !text.utf8.contains(0),
              let json = take(harper_lint(handle, text)),
              let lints = try? JSONDecoder().decode([HarperLint].self, from: Data(json.utf8))
        else { return nil }
        return lints
    }

    /// Corrected text, or nil on engine error / unsupported input (text containing NUL).
    public func fixAll(_ text: String) -> String? {
        guard !text.utf8.contains(0) else { return nil }
        return take(harper_fix_all(handle, text))
    }

    @discardableResult
    public func setPersonalWords(_ words: [String]) -> Bool {
        harper_set_personal_words(handle, words.joined(separator: "\n"))
    }

    /// kind: "Spelling", "Grammar", "Style", "Punctuation", "Capitalization", ...
    @discardableResult
    public func setKind(_ kind: String, enabled: Bool) -> Bool {
        harper_set_kind_enabled(handle, kind, enabled)
    }

    /// Returns false if the rule name is unknown.
    @discardableResult
    public func setRule(_ rule: String, enabled: Bool) -> Bool {
        harper_set_rule_enabled(handle, rule, enabled)
    }

    private func take(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { harper_string_free(p) }
        return String(cString: p)
    }
}
