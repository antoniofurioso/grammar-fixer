import Foundation

/// Word-level diff → minimal `TextEdit`s. Used to turn a whole-text AI rewrite into small edits
/// (so in-place editing keeps formatting) and to highlight changes in the preview.
enum WordDiff {
    /// Tokens: runs of letters/digits/apostrophes, runs of whitespace, or single other characters.
    private static func tokens(_ s: String) -> [NSRange] {
        let ns = s as NSString
        var out: [NSRange] = []
        var i = 0
        func kind(_ c: unichar) -> Int {
            if let u = Unicode.Scalar(c), CharacterSet.alphanumerics.contains(u) || c == 39 || c == 0x2019 { return 0 }
            if let u = Unicode.Scalar(c), CharacterSet.whitespacesAndNewlines.contains(u) { return 1 }
            return 2
        }
        while i < ns.length {
            let k = kind(ns.character(at: i))
            var j = i + 1
            if k != 2 { while j < ns.length, kind(ns.character(at: j)) == k { j += 1 } }
            else if CFStringIsSurrogateHighCharacter(ns.character(at: i)), j < ns.length { j += 1 }
            out.append(NSRange(location: i, length: j - i))
            i = j
        }
        return out
    }

    static func edits(from a: String, to b: String) -> [TextEdit] {
        if a == b { return [] }
        let na = a as NSString, nb = b as NSString
        let ta = tokens(a), tb = tokens(b)
        let sa = ta.map { na.substring(with: $0) }, sb = tb.map { nb.substring(with: $0) }
        let n = sa.count, m = sb.count
        // Too big for an O(n·m) table: one edit for the whole text.
        guard n * m <= 4_000_000 else {
            return [TextEdit(range: NSRange(location: 0, length: na.length), replacement: b)]
        }
        // LCS table (suffix lengths).
        var dp = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = sa[i] == sb[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var edits: [TextEdit] = []
        var i = 0, j = 0
        var pendA: NSRange?, pendB = ""
        func flush() {
            if let r = pendA { edits.append(TextEdit(range: r, replacement: pendB)) }
            pendA = nil; pendB = ""
        }
        func posA(_ i: Int) -> Int { i < n ? ta[i].location : na.length }
        while i < n || j < m {
            if i < n, j < m, sa[i] == sb[j] { flush(); i += 1; j += 1; continue }
            if pendA == nil { pendA = NSRange(location: posA(i), length: 0) }
            if j < m, i == n || dp[i][j + 1] >= dp[i + 1][j] {
                pendB += sb[j]; j += 1
            } else {
                pendA!.length += ta[i].length; i += 1
            }
        }
        flush()
        return edits
    }
}
