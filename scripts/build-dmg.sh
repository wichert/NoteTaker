#!/bin/sh
# Puts a built Note Taker.app in a DMG, with the window it opens in: a background and the places of
# the icons (scripts/dmg/). Signs nothing: scripts/release.sh does that.
#   scripts/build-dmg.sh APP DMG
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$1"
DMG="$2"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
chmod 755 "$STAGE"
# The names of the app, the background and the volume, and the file system, are those in
# scripts/dmg/make_layout.py: Finder finds the background and the icons' places by them.
ditto "$APP" "$STAGE/Note Taker.app"
ln -s /Applications "$STAGE/Applications"
cp "$ROOT/scripts/dmg/background.tiff" "$STAGE/.background.tiff"
cp "$ROOT/scripts/dmg/DS_Store" "$STAGE/.DS_Store"
hdiutil create -volname Notulist -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG" -quiet
