#!/bin/bash
# Installs the latest Grammar Fixer release into /Applications.
# curl -fsSL https://raw.githubusercontent.com/antoniofurioso/grammar-fixer/main/scripts/install.sh | bash
set -euo pipefail
REPO="antoniofurioso/grammar-fixer"
BUNDLE_ID="io.github.antoniofurioso.grammarfixer"
if [ "$(uname -m)" != "arm64" ]; then
  echo "Sorry: Grammar Fixer currently needs a Mac with Apple Silicon (M1 or later)." >&2
  exit 1
fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading latest release…"
curl -fsSL "https://github.com/$REPO/releases/latest/download/GrammarFixer.zip" -o "$TMP/GrammarFixer.zip"
ditto -x -k "$TMP/GrammarFixer.zip" "$TMP"

UPDATING=0
[ -d /Applications/GrammarFixer.app ] && UPDATING=1
pkill -x GrammarFixer 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x GrammarFixer >/dev/null || break; sleep 0.5; done
rm -rf /Applications/GrammarFixer.app
mv "$TMP/GrammarFixer.app" /Applications/
# Not notarized yet: make sure no quarantine flag blocks the first launch.
xattr -dr com.apple.quarantine /Applications/GrammarFixer.app 2>/dev/null || true

if [ "$UPDATING" = 1 ]; then
  # Each build has a new signature, so the old Accessibility grant no longer matches.
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  echo "Updated. macOS needs Accessibility permission again: the welcome window will guide you."
fi

open /Applications/GrammarFixer.app
echo "Installed. Look for the icon in your menu bar."
