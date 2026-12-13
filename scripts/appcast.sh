#!/bin/sh
# Adds a built release to the appcast that tells installed copies about updates (Sparkle).
#   scripts/appcast.sh VERSION
# Reads build/release/VERSION/NoteTaker-VERSION.zip and apps/apple/release/notes/VERSION.md,
# signs the zip with the update signing key in the login keychain (Sparkle's generate_keys), and
# updates apps/apple/release/appcast.xml: the checked-in record of every published version. The
# copy that installed apps read is uploaded with each release (scripts/publish.sh).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:?usage: scripts/appcast.sh VERSION}"
REPO="${RELEASES_REPO:-wichert/NoteTaker-releases}"
BIN="$("$ROOT/scripts/sparkle-tools.sh")"
ZIP="$ROOT/build/release/$VERSION/NoteTaker-$VERSION.zip"
NOTES="$ROOT/apps/apple/release/notes/$VERSION.md"
APPCAST="$ROOT/apps/apple/release/appcast.xml"
[ -f "$ZIP" ] || { echo "appcast: no $ZIP; run make release first" >&2; exit 1; }
[ -f "$NOTES" ] || { echo "appcast: no release notes in $NOTES (Dutch, then English)" >&2; exit 1; }

STAGE="$ROOT/build/appcast-$VERSION"
rm -rf "$STAGE" && mkdir -p "$STAGE"
cp "$ZIP" "$STAGE/"
cp "$NOTES" "$STAGE/NoteTaker-$VERSION.md"
[ -f "$APPCAST" ] && cp "$APPCAST" "$STAGE/appcast.xml"
"$BIN/generate_appcast" --download-url-prefix "https://github.com/$REPO/releases/download/v$VERSION/" \
  --embed-release-notes --maximum-deltas 0 -o "$STAGE/appcast.xml" "$STAGE"
cp "$STAGE/appcast.xml" "$APPCAST"
cp "$APPCAST" "$ROOT/build/release/$VERSION/appcast.xml"
echo "appcast: $APPCAST now lists $VERSION (copy in build/release/$VERSION/)"
