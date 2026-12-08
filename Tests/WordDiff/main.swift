// Standalone tests for Sources/GrammarFixer/WordDiff.swift (run by scripts/test.sh).
import Foundation
struct TextEdit: Equatable { var range: NSRange; var replacement: String; var message: String = "" }
func apply(_ e: [TextEdit], _ t: String) -> String { let s = NSMutableString(string: t); for x in e.reversed() { s.replaceCharacters(in: x.range, with: x.replacement) }; return s as String }
var fails = 0
for (a, b) in [("I has a apple and their is alot to do.", "I have an apple, and there is a lot to do."),
               ("Hello world", "Hello world"), ("", "New text"), ("Old text", ""),
               ("Line one\nLine two 😀 end", "Line 1\nLine two 😀 the end."),
               ("Keep this part. Change that bit.", "Keep this part. Alter that piece!")] {
    let e = WordDiff.edits(from: a, to: b)
    let ok = apply(e, a) == b
    if !ok { fails += 1 }
    print(ok ? "PASS" : "FAIL", e.count, "edits:", e.map { "\(($0.range.location, $0.range.length))→\($0.replacement.debugDescription)" }.joined(separator: " "))
}
print(fails == 0 ? "WordDiff: all passed ✓" : "WordDiff: \(fails) FAILED")
exit(fails == 0 ? 0 : 1)
