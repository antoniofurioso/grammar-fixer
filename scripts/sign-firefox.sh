#!/bin/bash
# Has Mozilla sign the extension (not listed in the store) and writes updates.json, which Firefox
# reads to update it. Needs WEB_EXT_API_KEY and WEB_EXT_API_SECRET.
# Usage: sign-firefox.sh <tag> <output folder>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAG="$1"; OUT="$2"; mkdir -p "$OUT"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cp -R "$ROOT/extension" "$TMP/extension"
"$ROOT/scripts/set-extension-version.sh" "$TMP/extension" "$TAG"
npx --yes web-ext@8 sign --channel unlisted --source-dir "$TMP/extension" --artifacts-dir "$TMP/signed"
XPI="$OUT/GrammarFixer-firefox.xpi"
mv "$TMP"/signed/*.xpi "$XPI"
V="${TAG#v}"; V="${V%%[-+]*}"
cat > "$OUT/updates.json" <<JSON
{"addons": {"grammar-fixer@antoniofurioso.github.io": {"updates": [{
  "version": "$V",
  "update_link": "https://github.com/antoniofurioso/grammar-fixer/releases/download/$TAG/GrammarFixer-firefox.xpi",
  "update_hash": "sha256:$(shasum -a 256 "$XPI" | cut -d' ' -f1)"
}]}}}
JSON
