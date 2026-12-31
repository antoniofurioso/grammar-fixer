import Foundation

/// Release version numbers ("0.6.0").
enum Version {
    static func isRelease(_ v: String) -> Bool { parts(v) != nil }

    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let a = parts(a), let b = parts(b) else { return false }
        return b.lexicographicallyPrecedes(a)
    }

    /// Exactly three plain numbers; anything else (dev and test builds) is never offered or updated.
    private static func parts(_ v: String) -> [Int]? {
        let p = v.split(separator: ".", omittingEmptySubsequences: false)
        let n = p.compactMap { $0.allSatisfy { ("0"..."9").contains($0) } ? Int($0) : nil }
        return p.count == 3 && n.count == 3 ? n : nil
    }
}
