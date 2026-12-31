#!/bin/bash
# GitHub Actions: puts the release certificate (SIGNING_P12 = base64, SIGNING_P12_PASSWORD) in a
# temporary keychain, where build-app.sh finds it.
set -euo pipefail
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
KEYCHAIN="${RUNNER_TEMP:?only for GitHub Actions}/signing.keychain-db"
KP="$(openssl rand -hex 16)"
printf %s "$SIGNING_P12" | base64 --decode > "$TMP/id.p12"
security create-keychain -p "$KP" "$KEYCHAIN"
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$KP" "$KEYCHAIN"
security import "$TMP/id.p12" -k "$KEYCHAIN" -P "$SIGNING_P12_PASSWORD" -T /usr/bin/codesign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KP" "$KEYCHAIN" >/dev/null
security list-keychains -d user -s "$KEYCHAIN" "$(security login-keychain | tr -d ' "')"
security find-identity -p codesigning | grep -F "GrammarFixer Local Signing"
