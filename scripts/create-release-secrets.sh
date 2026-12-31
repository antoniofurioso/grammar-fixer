#!/bin/bash
# Creates the certificate that signs releases and helps you save it as GitHub secrets. Run once, on your Mac:
# curl -fsSL https://raw.githubusercontent.com/antoniofurioso/grammar-fixer/main/scripts/create-release-secrets.sh | bash
# With the same signature on every release, updates install by themselves and macOS keeps the
# Accessibility permission. A new certificate means installed apps refuse the next update: keep this one.
set -euo pipefail
REPO="antoniofurioso/grammar-fixer"
NAME="GrammarFixer Local Signing"
KEEP="${GF_KEEP:-$HOME/GrammarFixer release key}"
# macOS's own openssl: newer ones (Homebrew) write a format macOS can't import.
SSL=/usr/bin/openssl
TMP="$(mktemp -d)"
trap 'security delete-keychain "$TMP/check.keychain-db" 2>/dev/null || true; rm -rf "$TMP"' EXIT

# Can macOS open this key with this password?
works() {
  security delete-keychain "$TMP/check.keychain-db" 2>/dev/null || true
  security create-keychain -p check "$TMP/check.keychain-db"
  security import "$1" -k "$TMP/check.keychain-db" -P "$2" >/dev/null 2>&1
}

PRINT=0; [ "${1:-}" = "--print" ] && PRINT=1 # CI: print a throwaway one instead
if [ $PRINT = 0 ] && [ -e "$KEEP" ]; then
  echo "\"$KEEP\" already exists: using the key in it."
  P12="$(cat "$KEEP/SIGNING_P12.txt")"; PASS="$(cat "$KEEP/SIGNING_P12_PASSWORD.txt")"
  printf %s "$P12" | base64 --decode > "$TMP/id.p12"
  if ! works "$TMP/id.p12" "$PASS"; then
    # Same key and certificate, in the format macOS accepts.
    (umask 077; "$SSL" pkcs12 -in "$TMP/id.p12" -passin pass:"$PASS" -nodes -out "$TMP/id.pem") ||
      { echo "The saved key can't be opened. Delete the folder \"$KEEP\" and run this again." >&2; exit 1; }
    "$SSL" pkcs12 -export -in "$TMP/id.pem" -name "$NAME" -out "$TMP/id.p12" -passout pass:"$PASS"
    P12="$(base64 < "$TMP/id.p12" | tr -d '\n')"
    (umask 077; printf %s "$P12" > "$KEEP/SIGNING_P12.txt")
    echo "Converted the key to a format macOS accepts."
  fi
else
  printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=%s\n[ext]\nbasicConstraints=critical,CA:false\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n' "$NAME" > "$TMP/cert.cnf"
  "$SSL" req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
  PASS="$("$SSL" rand -hex 24)"
  "$SSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" -out "$TMP/id.p12" -passout pass:"$PASS"
  P12="$(base64 < "$TMP/id.p12" | tr -d '\n')"
  [ $PRINT = 1 ] || (umask 077; mkdir "$KEEP"; printf %s "$P12" > "$KEEP/SIGNING_P12.txt"; printf %s "$PASS" > "$KEEP/SIGNING_P12_PASSWORD.txt")
fi
works "$TMP/id.p12" "$PASS" || { echo "macOS can't open the new key. Nothing was saved to GitHub." >&2; exit 1; }
if [ $PRINT = 1 ]; then printf "SIGNING_P12='%s'\nSIGNING_P12_PASSWORD='%s'\n" "$P12" "$PASS"; exit 0; fi
[ "${1:-}" = "--check" ] && { echo "The key works."; exit 0; }
echo "The key works. Now save it on GitHub, in two steps."
ask() {
  printf %s "$2" | pbcopy
  open "https://github.com/$REPO/settings/secrets/actions/$1" # the edit page if it exists
  echo; echo "$1 is copied. In the browser: click in the big box, press ⌘V, click the green button."
  echo "(Page not found? Go to https://github.com/$REPO/settings/secrets/actions, click \"New repository secret\", name it $1.)"
  printf "Then press Return here. "
  read -r < /dev/tty
}
ask SIGNING_P12 "$P12"
ask SIGNING_P12_PASSWORD "$PASS"
printf "" | pbcopy
echo "Done. A copy is in \"$KEEP\": move it somewhere safe (a password manager) and never share it."
