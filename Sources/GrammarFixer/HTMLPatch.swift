import Foundation

/// Applies plain-text edits directly to the text inside an app's own copied HTML, leaving every tag
/// untouched. Pasting that back keeps the original formatting (bold, links, headings, lists…).
///
/// Plain text and HTML are aligned on their non-whitespace characters (whitespace differs: HTML has
/// tags instead of newlines, collapses spaces, etc.). Returns nil when they don't line up.
enum HTMLPatch {
    /// One decoded UTF-16 unit of visible text and where it came from in the HTML source.
    private struct Unit {
        let char: UInt16
        let src: NSRange
    }

    /// Returns the patched HTML and how many edits couldn't be placed (whitespace-only changes).
    static func apply(_ edits: [TextEdit], plain: String, html: String) -> (html: String, skipped: Int)? {
        let units = visibleUnits(html)
        let p = Array(plain.utf16)

        // Non-whitespace characters on both sides must match one to one.
        let plainNW = p.indices.filter { !isSpace(p[$0]) }
        let htmlNW = units.indices.filter { !isSpace(units[$0].char) }
        guard plainNW.count == htmlNW.count,
              zip(plainNW, htmlNW).allSatisfy({ fold(p[$0]) == fold(units[$1].char) })
        else { return nil }

        // plain index → position in plainNW (only for non-whitespace indices)
        var nwIndex = [Int: Int]()
        for (k, i) in plainNW.enumerated() { nwIndex[i] = k }

        var ops: [(range: NSRange, text: String)] = []
        var skipped = 0
        for e in edits {
            let a0 = e.range.location, b0 = e.range.location + e.range.length
            let origHasText = p[a0..<b0].contains { !isSpace($0) }

            if !origHasText {
                // Insertion (e.g. a missing comma or word), possibly replacing whitespace.
                let ins = b0 > a0 ? e.replacement.trimmingCharacters(in: .whitespaces) : e.replacement
                guard ins.contains(where: { !$0.isWhitespace }) else { skipped += 1; continue }
                if a0 > 0, let k = nwIndex[a0 - 1] {
                    let src = units[htmlNW[k]].src // right after the previous word
                    ops.append((NSRange(location: src.location + src.length, length: 0), escape(ins)))
                } else if let k = plainNW.firstIndex(where: { $0 >= b0 }) {
                    ops.append((NSRange(location: units[htmlNW[k]].src.location, length: 0), escape(ins)))
                } else { skipped += 1 }
                continue
            }

            guard let t = trimmed(e, p) else { skipped += 1; continue }
            var a = t.0, b = t.1
            let repl = t.2
            // First/last non-whitespace plain chars inside [a, b).
            while a < b, nwIndex[a] == nil { a += 1 }
            while b > a, nwIndex[b - 1] == nil { b -= 1 }
            guard a < b, let first = nwIndex[a], let last = nwIndex[b - 1] else { skipped += 1; continue }
            let u0 = htmlNW[first], u1 = htmlNW[last]
            // Put the replacement where the first character was; delete the other text units in
            // between (tags in between stay, so markup remains balanced).
            ops.append((units[u0].src, escape(repl)))
            if u1 > u0 { for k in (u0 + 1)...u1 { ops.append((units[k].src, "")) } }
        }
        guard !ops.isEmpty else { return nil }

        // Dedupe units sharing one source range (an entity decoding to 2 UTF-16 units),
        // then merge adjacent deletions into the op before them.
        var seen = Set<String>()
        var merged: [(range: NSRange, text: String)] = []
        for op in ops.sorted(by: { ($0.range.location, $0.range.length) < ($1.range.location, $1.range.length) })
        where seen.insert("\(op.range.location):\(op.range.length)").inserted || op.range.length == 0 {
            if op.text.isEmpty, op.range.length > 0, let lastOp = merged.last, lastOp.range.length > 0,
               lastOp.range.location + lastOp.range.length == op.range.location {
                merged[merged.count - 1].range.length += op.range.length
            } else {
                merged.append(op)
            }
        }
        let s = NSMutableString(string: html)
        for op in merged.reversed() { s.replaceCharacters(in: op.range, with: op.text) }
        return (s as String, skipped)
    }

    /// Strips whitespace both sides share at the edges of an edit, so the edit covers
    /// only visible characters. nil if the edit only changes whitespace.
    private static func trimmed(_ e: TextEdit, _ p: [UInt16]) -> (Int, Int, String)? {
        var a = e.range.location, b = e.range.location + e.range.length
        var r = Array(e.replacement.utf16)
        while a < b, let f = r.first, isSpace(p[a]), p[a] == f { a += 1; r.removeFirst() }
        while a < b, let l = r.last, isSpace(p[b - 1]), p[b - 1] == l { b -= 1; r.removeLast() }
        let origNW = p[a..<b].filter { !isSpace($0) }
        let replNW = r.filter { !isSpace($0) }
        if origNW.isEmpty { return nil }
        if origNW == replNW && r.count == b - a { return nil }
        return (a, b, String(utf16CodeUnits: r, count: r.count))
    }

    // MARK: HTML scanning

    private static func visibleUnits(_ html: String) -> [Unit] {
        let h = Array(html.utf16)
        var out: [Unit] = []
        var i = 0
        var skipUntil: String? = nil // inside <style>/<script>/<head>/<title>

        while i < h.count {
            if h[i] == 60, let skipTo = special(h, i) { i = skipTo; continue } // comment / CDATA
            if h[i] == 60 { // '<'
                let start = i
                var quote: UInt16 = 0
                i += 1
                while i < h.count {
                    let c = h[i]
                    if quote != 0 { if c == quote { quote = 0 } }
                    else if c == 34 || c == 39 { quote = c }
                    else if c == 62 { break } // '>'
                    i += 1
                }
                let tag = String(utf16CodeUnits: Array(h[start..<min(i + 1, h.count)]), count: min(i + 1, h.count) - start).lowercased()
                i += 1
                let name = tagName(tag)
                if let end = skipUntil {
                    if name == "/" + end { skipUntil = nil }
                } else if ["style", "script", "head", "title"].contains(name), !tag.hasSuffix("/>") {
                    skipUntil = name
                }
                // Treat <br> like whitespace so words on either side don't merge.
                continue
            }
            if skipUntil != nil { i += 1; continue }
            if h[i] == 38, let (decoded, len) = entity(h, i) { // '&'
                for c in decoded { out.append(Unit(char: c, src: NSRange(location: i, length: len))) }
                i += len
                continue
            }
            out.append(Unit(char: h[i], src: NSRange(location: i, length: 1)))
            i += 1
        }
        return out
    }

    /// "div" for "<div class=…>", "/div" for "</div>".
    private static func tagName(_ tag: String) -> String {
        var body = tag.dropFirst() // after "<"
        var prefix = ""
        if body.first == "/" { prefix = "/"; body = body.dropFirst() }
        return prefix + String(body.prefix { $0.isLetter || $0.isNumber }).lowercased()
    }

    /// End index of a `<!-- … -->` comment or `<![CDATA[ … ]]>` block starting at `i`, else nil.
    private static func special(_ h: [UInt16], _ i: Int) -> Int? {
        func starts(_ s: String, at j: Int) -> Bool {
            let u = Array(s.utf16)
            return j + u.count <= h.count && Array(h[j..<(j + u.count)]) == u
        }
        let pairs = [("<!--", "-->"), ("<![CDATA[", "]]>")]
        for (open, close) in pairs where starts(open, at: i) {
            var j = i + open.utf16.count
            while j < h.count, !starts(close, at: j) { j += 1 }
            return min(j + close.utf16.count, h.count)
        }
        return nil
    }

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "rsquo": "\u{2019}", "lsquo": "\u{2018}", "rdquo": "\u{201D}", "ldquo": "\u{201C}",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "hellip": "\u{2026}",
    ]

    /// Accented letters (&eacute; &Agrave; …) and common symbols.
    private static let latin: [String: String] = {
        var t: [String: String] = [
            "szlig": "ß", "copy": "©", "reg": "®", "trade": "™", "euro": "€", "pound": "£", "yen": "¥",
            "cent": "¢", "sect": "§", "deg": "°", "plusmn": "±", "times": "×", "divide": "÷", "laquo": "«",
            "raquo": "»", "bull": "•", "middot": "·", "iexcl": "¡", "iquest": "¿", "para": "¶", "shy": "\u{00AD}",
        ]
        let marks: [(String, Character)] = [("grave", "\u{0300}"), ("acute", "\u{0301}"), ("circ", "\u{0302}"),
                                            ("tilde", "\u{0303}"), ("uml", "\u{0308}"), ("ring", "\u{030A}"),
                                            ("cedil", "\u{0327}")]
        for base in "aeiouycn" {
            for (suffix, mark) in marks {
                for letter in [String(base), String(base).uppercased()] {
                    let composed = (letter + String(mark)).precomposedStringWithCanonicalMapping
                    if composed.unicodeScalars.count == 1 { t[letter + suffix] = composed }
                }
            }
        }
        t["aelig"] = "æ"; t["AElig"] = "Æ"; t["oslash"] = "ø"; t["Oslash"] = "Ø"
        return t
    }()

    private static func entity(_ h: [UInt16], _ i: Int) -> ([UInt16], Int)? {
        var j = i + 1
        while j < h.count, j - i < 12, h[j] != 59 { j += 1 } // ';'
        guard j < h.count, h[j] == 59 else { return nil }
        let name = String(utf16CodeUnits: Array(h[(i + 1)..<j]), count: j - i - 1)
        let len = j - i + 1
        if name.hasPrefix("#") {
            let num = name.dropFirst()
            let v = num.lowercased().hasPrefix("x") ? UInt32(num.dropFirst(), radix: 16) : UInt32(num)
            guard let v, let scalar = Unicode.Scalar(v) else { return nil }
            return (Array(String(scalar).utf16), len)
        }
        if let s = named[name] ?? latin[name] { return (Array(s.utf16), len) }
        return nil // unknown entity → alignment fails → caller falls back safely
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func isSpace(_ c: UInt16) -> Bool {
        c == 32 || c == 9 || c == 10 || c == 13 || c == 12 || c == 0xA0 || c == 0x200B || c == 0xFEFF
    }

    /// Curly/straight quotes and apostrophes are often converted when copying: treat them as equal.
    private static func fold(_ c: UInt16) -> UInt16 {
        switch c {
        case 0x2018, 0x2019: return 39
        case 0x201C, 0x201D: return 34
        default: return c
        }
    }
}
