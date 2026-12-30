#!/bin/sh
# Makes the update feed for a built release (scripts/release.sh): appcast.xml, next to its ZIP. Installed
# copies read the one of the newest published release (SUFeedURL in macOS/Info.plist).
#
#   scripts/appcast.sh FOLDER < release-notes.md     for example build/release/0.1.0
#
# The ZIP, the feed and the notes in it are signed with the update key: SPARKLE_PRIVATE_KEY if it is
# set (the release workflow), otherwise the one in the login keychain (Sparkle's generate_keys).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "appcast: $*" >&2; exit 1; }
OUT="${1:?usage: scripts/appcast.sh FOLDER < release-notes.md}"
[ -d "$OUT" ] || fail "no folder $OUT; run make release first"
OUT="$(cd "$OUT" && pwd)"
set -- "$OUT"/NoteTaker-*.zip
[ $# = 1 ] && [ -f "$1" ] || fail "not one NoteTaker-<version>.zip in $OUT"
ZIP="$1"
VERSION="$(basename "$ZIP" .zip)"; VERSION="${VERSION#NoteTaker-}"
BIN="$("$ROOT/scripts/sparkle-tools.sh")"

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/appcast.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
rm -f "$OUT/appcast.xml"
cp "$ZIP" "$STAGE/"
cat > "$STAGE/NoteTaker-$VERSION.md"
grep -q '[^[:space:]]' "$STAGE/NoteTaker-$VERSION.md" || fail "no release notes on standard input"

set -- --download-url-prefix "https://github.com/wichert/NoteTaker/releases/download/v$VERSION/" \
  --link https://github.com/wichert/NoteTaker --embed-release-notes --maximum-deltas 0 \
  -o "$STAGE/appcast.xml" "$STAGE"
if [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then
  printf '%s\n' "$SPARKLE_PRIVATE_KEY" | "$BIN/generate_appcast" --ed-key-file - "$@"
else
  "$BIN/generate_appcast" "$@"
fi

# With a key that doesn't belong to the app's SUPublicEDKey, generate_appcast only warns.
grep -q "<sparkle:shortVersionString>$VERSION<" "$STAGE/appcast.xml" || fail "the feed does not list $VERSION"
grep -q 'sparkle:edSignature=' "$STAGE/appcast.xml" ||
  fail "the update is not signed. Does the private key belong to SUPublicEDKey in apps/apple/macOS/Info.plist?"
grep -q 'sparkle-signatures' "$STAGE/appcast.xml" ||
  fail "the feed itself is not signed (SURequireSignedFeed in apps/apple/macOS/Info.plist)"
mv "$STAGE/appcast.xml" "$OUT/appcast.xml"
echo "appcast: $OUT/appcast.xml"
