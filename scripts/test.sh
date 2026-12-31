#!/bin/bash
# Step 1 smoke test: build Rust lib, run Rust tests, then the Swift test.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/build-rust.sh"
# Same target and settings as build-rust.sh: otherwise cargo compiles everything again, here and in build-app.sh.
(cd "$ROOT/harper-ffi" && MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --release -q --target aarch64-apple-darwin)
cd "$ROOT"
rm -f "$(swift build -c release --show-bin-path)/harper-test" # force relink against fresh Rust lib
swift run -c release harper-test
# HTMLPatch tests (compiled standalone: the app target is an executable)
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
swiftc -O "$ROOT/Tests/HTMLPatch/main.swift" "$ROOT/Sources/GrammarFixer/HTMLPatch.swift" -o "$OUT/htmlpatch-test"
"$OUT/htmlpatch-test"
swiftc -O "$ROOT/Tests/WordDiff/main.swift" "$ROOT/Sources/GrammarFixer/WordDiff.swift" -o "$OUT/worddiff-test"
"$OUT/worddiff-test"
swiftc -O "$ROOT/Tests/Version/main.swift" "$ROOT/Sources/GrammarFixer/Version.swift" -o "$OUT/version-test"
"$OUT/version-test"
