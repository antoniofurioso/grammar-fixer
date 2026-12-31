#!/bin/bash
# Builds dist/GrammarFixer.app (Apple Silicon) and dist/GrammarFixer.zip.
# Usage: scripts/build-app.sh [version]     e.g. scripts/build-app.sh 0.1.0
# Signing: SIGN_IDENTITY if set; else "GrammarFixer Local Signing" if present (see
# scripts/create-signing-cert.sh; keeps Accessibility permission across rebuilds); else ad-hoc.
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
for b in "$BIN"/*.bundle; do if [ -e "$b" ]; then cp -R "$b" "$APP/Contents/Resources/"; fi; done
cp LICENSE NOTICE "$APP/Contents/Resources/"
# Unpacked browser extension (Preferences → Browsers → Show extension folder)
EXT="$APP/Contents/Resources/BrowserExtension"
cp -R extension "$EXT"
"$ROOT/scripts/set-extension-version.sh" "$EXT" "$VERSION"
# Signed by Mozilla (release builds with AMO keys, see release.yml): one-click install in Firefox
if [ -n "${FIREFOX_XPI:-}" ]; then cp "$FIREFOX_XPI" "$APP/Contents/Resources/GrammarFixer-firefox.xpi"; fi

if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="-"
  security find-identity -p codesigning | grep -qF "\"GrammarFixer Local Signing\"" && SIGN_IDENTITY="GrammarFixer Local Signing"
fi
echo "Signing with: $SIGN_IDENTITY"
codesign --force --deep --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

(cd "$ROOT/dist" && ditto -c -k --keepParent GrammarFixer.app GrammarFixer.zip)
echo "Built $APP ($VERSION)"
