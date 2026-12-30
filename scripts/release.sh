#!/bin/sh
# Builds a release of the macOS app: archive, export (Developer ID), checks, notarization, DMG and
# ZIP, Gatekeeper checks. Output: build/release/<version>/. Uploads nothing: the release workflow
# does (.github/workflows/release.yml).
#
#   scripts/release.sh            a full, signed and notarized release
#   scripts/release.sh --unsigned the same without the certificate: ad-hoc signed, not notarized, in
#                                 build/release/<version>-unsigned/. Checks what can be checked
#
# For CI, with --unsigned only: CORE_BUILT=1 uses the Rust core that is already built, and
# COMPILATION_CACHE=FOLDER takes compiled files from Xcode's compilation cache in FOLDER. A signed
# release always builds everything itself.
#
# One-time setup (docs/release.md): a "Developer ID Application" certificate for team
# RW4C3Y8FJF in the login keychain, the provisioning profile "Notulist Developer ID" (iCloud,
# ADR 0012), and notarization credentials stored under the profile name in $NOTARY_PROFILE
# (default "notetaker") with `xcrun notarytool store-credentials`. The release workflow has them in
# a keychain of its own: NOTARY_KEYCHAIN is its path.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEAM=RW4C3Y8FJF
PROFILE_NAME="${NOTARY_PROFILE:-notetaker}"
PROJECT="$ROOT/apps/apple/NoteTaker.xcodeproj"
SCHEME=NoteTaker-macOS
APP_NAME="Note Taker"
UNSIGNED=0
[ "${1:-}" = "--unsigned" ] && UNSIGNED=1

step() { printf '\n== %s\n' "$*"; }
fail() { printf '\nrelease: %s\n' "$*" >&2; exit 1; }

# 1. The tree and the version.
cd "$ROOT"
if [ "$UNSIGNED" = 0 ] && [ -n "$(git status --porcelain)" ]; then
  fail "the working tree has changes; commit or stash them first (a release is built from a commit)"
fi
# The build number is the commit count, so a checkout needs its whole history (CI's is one commit).
if [ "$UNSIGNED" = 0 ] && [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  fail "this checkout doesn't have the whole history, so the build number would be too low (git fetch --unshallow)"
fi
BUILD="$(git rev-list --count HEAD)"
VERSION="$(sed -n 's/^MARKETING_VERSION = \([0-9][0-9.]*\).*/\1/p' "$ROOT/apps/apple/Config/Version.xcconfig")"
[ -n "$VERSION" ] || fail "no MARKETING_VERSION in apps/apple/Config/Version.xcconfig"
OUT="$ROOT/build/release/$VERSION"
[ "$UNSIGNED" = 1 ] && OUT="$ROOT/build/release/$VERSION-unsigned"
rm -rf "$OUT" && mkdir -p "$OUT"
step "Note Taker $VERSION (build $BUILD) from $(git rev-parse --short HEAD) → $OUT"

IDENTITY="Developer ID Application"
notary() { # subcommand and arguments, with the stored credentials
  xcrun notarytool "$@" --keychain-profile "$PROFILE_NAME" ${NOTARY_KEYCHAIN:+--keychain "$NOTARY_KEYCHAIN"}
}
notarize() { # file, name for the results, what it is
  notary submit "$1" --wait --timeout 45m --output-format json > "$OUT/notarize-$2.json" || true
  grep -q '"status" *: *"Accepted"' "$OUT/notarize-$2.json" && return
  cat "$OUT/notarize-$2.json" >&2
  id="$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' "$OUT/notarize-$2.json" | head -1)"
  [ -z "$id" ] || { notary log "$id" "$OUT/notarize-$2-log.json" && cat "$OUT/notarize-$2-log.json" >&2; } || true
  fail "notarization of $3 was not accepted (above, and in $OUT/notarize-$2*.json)"
}
if [ "$UNSIGNED" = 0 ]; then
  security find-identity -v -p codesigning | grep -q "Developer ID Application: .*($TEAM)" ||
    fail "no \"Developer ID Application\" certificate for team $TEAM in the keychain.
  Create it in Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application
  (docs/release.md), or run with --unsigned to build and check everything up to signing."
  profile="$("$ROOT/scripts/mac-profile.py" 2>&1)" || fail "$profile"
  echo "provisioning profile $profile"
  notary history >/dev/null 2>&1 ||
    fail "no notarization credentials under the profile \"$PROFILE_NAME\".
  Store them once with: xcrun notarytool store-credentials $PROFILE_NAME (docs/release.md)."
fi

# 2. Build.
if [ "$UNSIGNED" = 1 ] && [ "${CORE_BUILT:-0}" = 1 ]; then
  step "Rust core: already built"
else
  step "Rust core (release)"
  PROFILE=release "$ROOT/scripts/build-apple-core.sh"
fi

step "Archive"
ARCHIVE="$OUT/NoteTaker.xcarchive"
if [ "$UNSIGNED" = 1 ]; then
  set -- CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= OTHER_CODE_SIGN_FLAGS=--timestamp=none
  [ -z "${COMPILATION_CACHE:-}" ] ||
    set -- "$@" COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$COMPILATION_CACHE"
else
  # With iCloud: the project then chooses those entitlements and the provisioning profile.
  set -- "CODE_SIGN_IDENTITY=$IDENTITY" "DEVELOPMENT_TEAM=$TEAM" OTHER_CODE_SIGN_FLAGS=--timestamp NOTETAKER_ICLOUD=YES
fi
xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" \
  -derivedDataPath "$ROOT/build/DerivedData-release" \
  CURRENT_PROJECT_VERSION="$BUILD" CODE_SIGN_STYLE=Manual "$@" -quiet

step "Export"
if [ "$UNSIGNED" = 1 ]; then
  mkdir -p "$OUT/export"
  ditto "$ARCHIVE/Products/Applications/$APP_NAME.app" "$OUT/export/$APP_NAME.app"
else
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
    -exportOptionsPlist "$ROOT/apps/apple/ExportOptions.plist" -quiet
fi
APP="$OUT/export/$APP_NAME.app"
[ -d "$APP" ] || fail "export produced no $APP_NAME.app"

# 3. Checks before anything leaves this Mac.
step "Checks"
"$ROOT/scripts/check-release.sh" "$APP" $([ "$UNSIGNED" = 1 ] && echo --unsigned)

# 4. Notarize the app, then staple the ticket to it.
if [ "$UNSIGNED" = 0 ]; then
  step "Notarize the app"
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  notarize "$OUT/notarize.zip" app "the app"
  rm "$OUT/notarize.zip"
  xcrun stapler staple "$APP"
fi

# 5. Packages: a ZIP for updates (Sparkle) and a DMG for the first install.
step "ZIP and DMG"
ZIP="$OUT/NoteTaker-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
DMG="$OUT/NoteTaker-$VERSION.dmg"
STAGE="$OUT/dmg"
mkdir -p "$STAGE" && ditto "$APP" "$STAGE/$APP_NAME.app" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Notulist $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG" -quiet
rm -rf "$STAGE"
if [ "$UNSIGNED" = 1 ]; then
  step "Done, without the certificate (--unsigned): $DMG and $ZIP, not signed and not for others"
  exit 0
fi
codesign --sign "$IDENTITY" --timestamp "$DMG"
notarize "$DMG" dmg "the DMG"
xcrun stapler staple "$DMG"

# 6. Gatekeeper, as a downloaded copy would be judged.
step "Gatekeeper"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"
TRY="$OUT/quarantine-test"
mkdir -p "$TRY" && ditto -x -k "$ZIP" "$TRY"
xattr -w com.apple.quarantine "0081;$(printf '%x' "$(date +%s)");Safari;" "$TRY/$APP_NAME.app"
spctl --assess --type execute --verbose=2 "$TRY/$APP_NAME.app"
rm -rf "$TRY"

step "Done: $DMG and $ZIP (build $BUILD)"
