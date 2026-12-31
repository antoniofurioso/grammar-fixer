#!/bin/bash
# Creates the certificate that signs releases and helps you save it as GitHub secrets. Run once, on your Mac:
# curl -fsSL https://raw.githubusercontent.com/antoniofurioso/grammar-fixer/main/scripts/create-release-secrets.sh | bash
# With the same signature on every release, updates install by themselves and macOS keeps the
# Accessibility permission. A new certificate means installed apps refuse the next update: keep this one.
set -euo pipefail
REPO="antoniofurioso/grammar-fixer"
NAME="GrammarFixer Local Signing"
KEEP="$HOME/GrammarFixer release key"
PRINT=0; [ "${1:-}" = "--print" ] && PRINT=1 # CI: print a throwaway one instead
if [ $PRINT = 0 ] && [ -e "$KEEP" ]; then
  echo "\"$KEEP\" already exists: using the key in it."
  P12="$(cat "$KEEP/SIGNING_P12.txt")"; PASS="$(cat "$KEEP/SIGNING_P12_PASSWORD.txt")"
else
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=%s\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' "$NAME" > "$TMP/cert.cnf"
  openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  PASS="$(openssl rand -hex 24)"
  LEGACY=""; openssl version | grep -q "^OpenSSL 3" && LEGACY="-legacy"
  openssl pkcs12 -export $LEGACY -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" -out "$TMP/id.p12" -passout pass:"$PASS"
  P12="$(base64 < "$TMP/id.p12" | tr -d '\n')"
  if [ $PRINT = 1 ]; then printf "SIGNING_P12='%s'\nSIGNING_P12_PASSWORD='%s'\n" "$P12" "$PASS"; exit 0; fi
  (umask 077; mkdir "$KEEP"; printf %s "$P12" > "$KEEP/SIGNING_P12.txt"; printf %s "$PASS" > "$KEEP/SIGNING_P12_PASSWORD.txt")
fi
ask() {
  printf %s "$2" | pbcopy
  open "https://github.com/$REPO/settings/secrets/actions/new"
  echo; echo "The browser opened \"New secret\". Name: $1"
  echo "Secret: press ⌘V (already copied). Click \"Add secret\", then press Return here."
  read -r < /dev/tty
}
ask SIGNING_P12 "$P12"
ask SIGNING_P12_PASSWORD "$PASS"
printf "" | pbcopy
echo "Done. A copy is in \"$KEEP\": move it somewhere safe (a password manager) and never share it."
