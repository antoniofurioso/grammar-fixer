#!/bin/bash
# Installs the latest Grammar Fixer release into /Applications.
# curl -fsSL https://raw.githubusercontent.com/antoniofurioso/grammar-fixer/main/scripts/install.sh | bash
set -euo pipefail
REPO="antoniofurioso/grammar-fixer"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading latest release…"
curl -fsSL "https://github.com/$REPO/releases/latest/download/GrammarFixer.zip" -o "$TMP/GrammarFixer.zip"
ditto -x -k "$TMP/GrammarFixer.zip" "$TMP"

pkill -x GrammarFixer 2>/dev/null || true
rm -rf /Applications/GrammarFixer.app
mv "$TMP/GrammarFixer.app" /Applications/
# The build is not notarized yet: remove the download quarantine flag so macOS lets it open.
xattr -dr com.apple.quarantine /Applications/GrammarFixer.app 2>/dev/null || true

open /Applications/GrammarFixer.app
echo "Installed. Look for the icon in your menu bar."
