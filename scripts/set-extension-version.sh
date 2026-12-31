#!/bin/bash
# Gives an extension folder the app's version. Usage: set-extension-version.sh <folder> <version>
set -euo pipefail
V="${2#v}"; V="${V%%[-+]*}" # browsers only accept plain numbers
sed -i.bak -E "s/^(  \"version\": )\"[^\"]*\"/\1\"$V\"/" "$1/manifest.json"
rm "$1/manifest.json.bak"
grep -q "^  \"version\": \"$V\"" "$1/manifest.json"
