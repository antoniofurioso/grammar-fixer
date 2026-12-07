#!/bin/bash
# Builds dist/GrammarFixer.app (Apple Silicon) and dist/GrammarFixer.zip.
# Usage: scripts/build-app.sh [version]     e.g. scripts/build-app.sh 0.1.0
# Signing: ad-hoc by default. Set SIGN_IDENTITY="Developer ID Application: ..." to sign for real.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-0.0.0-dev}"
[[ "$VERSION" =~ ^[0-9A-Za-z.+-]+$ ]] || { echo "Bad version: $VERSION" >&2; exit 1; }
BUILD="$(date +%Y%m%d%H%M)"
APP="$ROOT/dist/GrammarFixer.app"

"$ROOT/scripts/build-rust.sh"
cd "$ROOT"
BIN="$(swift build -c release --show-bin-path)"
# SwiftPM doesn't track the Rust .a, so force a relink.
rm -f "$BIN/GrammarFixer"
swift build -c release --product GrammarFixer

rm -rf "$ROOT/dist" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/GrammarFixer" "$APP/Contents/MacOS/"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"
# SwiftPM resource bundles, if any dependency ever adds one
for b in "$BIN"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$APP/Contents/Resources/"; done
cp LICENSE NOTICE "$APP/Contents/Resources/"

codesign --force --deep --options runtime --timestamp=none --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --deep --strict "$APP"

(cd "$ROOT/dist" && ditto -c -k --keepParent GrammarFixer.app GrammarFixer.zip)
echo "Built $APP ($VERSION)"
