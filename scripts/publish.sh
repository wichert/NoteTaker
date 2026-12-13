#!/bin/sh
# Publishes a built release: a GitHub Release v<VERSION> in the public releases repository with
# the DMG (first installs), the ZIP and appcast.xml (updates) and SHA256SUMS. Installed copies
# see the update as soon as this release is the latest one.
#   scripts/publish.sh VERSION
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:?usage: scripts/publish.sh VERSION}"
REPO="${RELEASES_REPO:-wichert/NoteTaker-releases}"
OUT="$ROOT/build/release/$VERSION"
for f in "NoteTaker-$VERSION.dmg" "NoteTaker-$VERSION.zip" appcast.xml SHA256SUMS; do
  [ -f "$OUT/$f" ] || { echo "publish: no $OUT/$f (make release, then make appcast VERSION=$VERSION)" >&2; exit 1; }
done
grep -q "<sparkle:shortVersionString>$VERSION<" "$OUT/appcast.xml" || { echo "publish: appcast.xml does not list $VERSION" >&2; exit 1; }
xcrun stapler validate -q "$OUT/NoteTaker-$VERSION.dmg" || { echo "publish: the DMG is not notarized" >&2; exit 1; }

printf 'Publish Notulist %s to https://github.com/%s (public)? [y/N] ' "$VERSION" "$REPO"
read -r answer
[ "$answer" = y ] || { echo "publish: nothing published"; exit 1; }
NOTES="$ROOT/apps/apple/release/notes/$VERSION.md"
gh release create "v$VERSION" --repo "$REPO" --title "Notulist $VERSION" --notes-file "$NOTES" \
  "$OUT/NoteTaker-$VERSION.dmg" "$OUT/NoteTaker-$VERSION.zip" "$OUT/appcast.xml" "$OUT/SHA256SUMS"
echo "publish: https://github.com/$REPO/releases/tag/v$VERSION"
