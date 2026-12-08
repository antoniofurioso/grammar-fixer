#!/bin/bash
# Creates a self-signed code-signing certificate "GrammarFixer Local Signing" in your login keychain.
# Why: with a stable signature macOS keeps the Accessibility permission across rebuilds/updates.
# Run once. Safe to re-run (does nothing if it already exists).
set -euo pipefail
NAME="GrammarFixer Local Signing"
if security find-identity -p codesigning | grep -qF "\"$NAME\""; then
  echo "Certificate \"$NAME\" already exists."; exit 0
fi
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS="grammarfixer-tmp"
LEGACY=""; openssl version | grep -q "^OpenSSL 3" && LEGACY="-legacy"
openssl pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
  -out "$TMP/id.p12" -passout pass:"$PASS"
security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -P "$PASS" -T /usr/bin/codesign
echo "Created \"$NAME\". The first signing may ask for your login keychain password: choose \"Always Allow\"."
