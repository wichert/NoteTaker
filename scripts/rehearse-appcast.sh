#!/bin/sh
# Tries what a release does after signing (scripts/appcast.sh) on an unsigned build, with an update key
# made for the occasion. Needs no secrets and publishes nothing, so CI runs it for every pull request.
#   scripts/release.sh --unsigned && scripts/rehearse-appcast.sh
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(sed -n 's/^MARKETING_VERSION = \([0-9][0-9.]*\).*/\1/p' "$ROOT/apps/apple/Config/Version.xcconfig")"
APP="$ROOT/build/release/$VERSION-unsigned/export/Note Taker.app"
[ -d "$APP" ] || { echo "rehearse-appcast: no $APP; run scripts/release.sh --unsigned first" >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/rehearse-appcast.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/key.swift" <<'SWIFT'
import CryptoKit
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
swift "$TMP/key.swift" > "$TMP/keys"
swift "$TMP/key.swift" > "$TMP/other-keys"
read -r private public < "$TMP/keys"
read -r other _ < "$TMP/other-keys"

# The app with that key's public half in it, as the real one has ours.
ditto "$APP" "$TMP/Note Taker.app"
plutil -replace SUPublicEDKey -string "$public" "$TMP/Note Taker.app/Contents/Info.plist"
codesign --force --sign - --options runtime --preserve-metadata=entitlements "$TMP/Note Taker.app"
mkdir "$TMP/release"
ZIP="$TMP/release/NoteTaker-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$TMP/Note Taker.app" "$ZIP"

printf '### Features\n\n* A rehearsal\n' > "$TMP/notes.md"
SPARKLE_PRIVATE_KEY="$private" "$ROOT/scripts/appcast.sh" "$TMP/release" < "$TMP/notes.md"
cat "$TMP/release/appcast.xml"

BIN="$("$ROOT/scripts/sparkle-tools.sh")"
signature="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$TMP/release/appcast.xml")"
printf '%s\n' "$private" | "$BIN/sign_update" --verify --ed-key-file - "$ZIP" "$signature"
printf '%s\n' "$private" | "$BIN/sign_update" --verify --ed-key-file - "$TMP/release/appcast.xml"

# The wrong key has to stop a release: installed copies would refuse the update.
if SPARKLE_PRIVATE_KEY="$other" "$ROOT/scripts/appcast.sh" "$TMP/release" < "$TMP/notes.md" > "$TMP/other.log" 2>&1; then
  echo "rehearse-appcast: a feed was made with a key that is not the app's" >&2; exit 1
fi
[ ! -e "$TMP/release/appcast.xml" ] || { echo "rehearse-appcast: a refused feed was left behind" >&2; exit 1; }
grep '^appcast: the update is not signed' "$TMP/other.log" || { cat "$TMP/other.log" >&2; exit 1; }
echo "rehearse-appcast: the feed is signed, and another key is refused"
