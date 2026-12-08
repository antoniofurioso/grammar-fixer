// Standalone tests for Sources/GrammarFixer/HTMLPatch.swift (run by scripts/test.sh).
import Foundation
struct TextEdit { var range: NSRange; var replacement: String }
var failures = 0
func check(_ name: String, _ edits: [(Int, Int, String)], _ plain: String, _ html: String, _ expect: String?) {
    let e = edits.map { TextEdit(range: NSRange(location: $0.0, length: $0.1), replacement: $0.2) }
    let got = HTMLPatch.apply(e, plain: plain, html: html)?.html
    if got != expect { failures += 1 }
    print(got == expect ? "PASS" : "FAIL", name, got == expect ? "" : "\n  got: \(got ?? "nil")\n  exp: \(expect ?? "nil")")
}
// Docs-like: bold wrapper, spans, paragraphs, entity
let html = #"<meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-abc"><p dir="ltr"><span style="font-weight:700">I has</span><span> a apple &amp; their</span></p><p><span>is alot.</span></p></b>"#
let plain = "I has a apple & their\nis alot."
// edits: has->have (2,3), a->an (6,1), their->there (16,5), alot->a lot (25,4)
check("docs", [(2,3,"have"),(6,1,"an"),(16,5,"there"),(25,4,"a lot")], plain, html,
  #"<meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-abc"><p dir="ltr"><span style="font-weight:700">I have</span><span> an apple &amp; there</span></p><p><span>is a lot.</span></p></b>"#)
// edit spanning two spans: "teh end" where "te" bold, "h" not
check("split", [(0,3,"the")], "teh end", "<b>te</b>h end", "<b>the</b> end")
// mismatch → nil
check("mismatch", [(0,1,"X")], "abc", "<p>xyz</p>", nil)
// style/head ignored
check("style", [(0,3,"the")], "teh", "<html><head><style>p{color:red}</style><title>t</title></head><body><p>teh</p></body></html>", "<html><head><style>p{color:red}</style><title>t</title></head><body><p>the</p></body></html>")
// escaping in replacement
check("escape", [(0,3,"a&b")], "xyz", "<p>xyz</p>", "<p>a&amp;b</p>")

check("insert-comma", [(5,0,",")], "Hello world", "<p>Hello world</p>", "<p>Hello, world</p>")
check("insert-word", [(10,0,"the ")], "I went to store", "<p>I went to <b>store</b></p>", "<p>I went to <b>the store</b></p>")
check("header-not-head", [(0,3,"the")], "teh x", "<header>teh</header> x", "<header>the</header> x")
check("comment", [(0,3,"the")], "teh", "<!-- a > 'b --><p>teh</p>", "<!-- a > 'b --><p>the</p>")
check("entity", [(5,3,"the")], "café teh", "<p>caf&eacute; teh</p>", "<p>caf&eacute; the</p>")
check("chrome-frag", [(0,1,"A")], "a", "<html><body><!--StartFragment--><span>a</span><!--EndFragment--></body></html>", "<html><body><!--StartFragment--><span>A</span><!--EndFragment--></body></html>")

print(failures == 0 ? "HTMLPatch: all passed ✓" : "HTMLPatch: \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
