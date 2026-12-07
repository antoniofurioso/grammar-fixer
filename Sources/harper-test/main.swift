import Foundation
import HarperKit

// Step 1 smoke test: fix a hardcoded sentence through Rust -> C -> Swift.
guard let harper = Harper() else { fatalError("Could not create Harper engine") }

let input = "This is an test. I has a apple, and their is alot of things to fix here."
print("harper-core \(Harper.coreVersion)\n")
print("Original:  \(input)")

let t0 = Date()
let lints = harper.lint(input) ?? []
let fixed = harper.fixAll(input) ?? input
let ms = Int(Date().timeIntervalSince(t0) * 1000)

let ns = input as NSString
for l in lints {
    let bad = ns.substring(with: l.range)
    print("  • [\(l.kind)] \"\(bad)\" → \"\(l.suggestion ?? "—")\"  (\(l.message))")
}
print("Corrected: \(fixed)")
print("\n(\(lints.count) issues, \(ms) ms)")

// Assertions
var failed = false
func check(_ cond: Bool, _ msg: String) { if !cond { print("FAIL: \(msg)"); failed = true } }
check(harper.fixAll("This is an test.") == "This is a test.", "article fix")
check(harper.fixAll("All good here.") == "All good here.", "clean text unchanged")
check((harper.lint("😀 This is an test.") ?? []).contains { ("😀 This is an test." as NSString).substring(with: $0.range) == "an" },
      "UTF-16 ranges with emoji")
harper.setPersonalWords(["Zbigniewski"])
check(!(harper.lint("My name is Zbigniewski.") ?? []).contains { $0.kind == "Spelling" }, "personal dictionary")

check(harper.fixAll("bad\u{0}text") == nil, "NUL input rejected")
check(!harper.setRule("NoSuchRule", enabled: false), "unknown rule rejected")

print(failed ? "\nSOME CHECKS FAILED" : "\nAll checks passed ✓")
exit(failed ? 1 : 0)
