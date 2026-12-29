#!/bin/sh
# Builds a release of the macOS app: archive, export (Developer ID), checks, notarization, DMG and
# ZIP, Gatekeeper checks. Output: build/release/<version>/. Uploads nothing (scripts/publish.sh).
#
#   scripts/release.sh            a full, signed and notarized release
#   scripts/release.sh --unsigned everything up to signing (ad-hoc signed): builds and checks
#                                 what can be checked without the Developer ID certificate
#
# For CI, with --unsigned only: CORE_BUILT=1 uses the Rust core that is already built, and
# COMPILATION_CACHE=FOLDER takes compiled files from Xcode's compilation cache in FOLDER. A signed
# release always builds everything itself.
#
# One-time setup (docs/release.md): a "Developer ID Application" certificate for team
# RW4C3Y8FJF in the login keychain, the provisioning profile "Notulist Developer ID" (iCloud,
# ADR 0012), and notarization credentials stored under the profile name in $NOTARY_PROFILE
# (default "notetaker") with `xcrun notarytool store-credentials`.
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
BUILD="$(git rev-list --count HEAD)"
VERSION="$(sed -n 's/.*MARKETING_VERSION = \(.*\);/\1/p' "$PROJECT/project.pbxproj" | sort -u)"
[ "$(printf '%s\n' "$VERSION" | wc -l | tr -d ' ')" = 1 ] || fail "MARKETING_VERSION differs between configurations: $VERSION"
OUT="$ROOT/build/release/$VERSION"
[ "$UNSIGNED" = 1 ] && OUT="$ROOT/build/release/$VERSION-unsigned"
rm -rf "$OUT" && mkdir -p "$OUT"
step "Note Taker $VERSION (build $BUILD) from $(git rev-parse --short HEAD) → $OUT"

IDENTITY="Developer ID Application"
if [ "$UNSIGNED" = 0 ]; then
  security find-identity -v -p codesigning | grep -q "Developer ID Application: .*($TEAM)" ||
    fail "no \"Developer ID Application\" certificate for team $TEAM in the keychain.
  Create it in Xcode → Settings → Accounts → Manage Certificates → + → Developer ID Application
  (docs/release.md), or run with --unsigned to build and check everything up to signing."
  profile="$("$ROOT/scripts/mac-profile.py" 2>&1)" || fail "$profile"
  echo "provisioning profile $profile"
  xcrun notarytool history --keychain-profile "$PROFILE_NAME" >/dev/null 2>&1 ||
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

if [ "$UNSIGNED" = 1 ]; then
  ditto -c -k --keepParent "$APP" "$OUT/NoteTaker-$VERSION-unsigned.zip"
  step "Stopped before signing (--unsigned). Built and checked: $APP"
  exit 0
fi

# 4. Notarize the app, then staple the ticket to it.
step "Notarize the app"
ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
xcrun notarytool submit "$OUT/notarize.zip" --keychain-profile "$PROFILE_NAME" --wait \
  --output-format json > "$OUT/notarize-app.json" || true
grep -q '"status" *: *"Accepted"' "$OUT/notarize-app.json" || {
  id="$(sed -n 's/.*"id" *: *"\([^"]*\)".*/\1/p' "$OUT/notarize-app.json" | head -1)"
  [ -n "$id" ] && xcrun notarytool log "$id" --keychain-profile "$PROFILE_NAME" "$OUT/notarize-app-log.json" || true
  fail "notarization of the app was not accepted: see $OUT/notarize-app.json and notarize-app-log.json"
}
rm "$OUT/notarize.zip"
xcrun stapler staple "$APP"

# 5. Packages: a ZIP for updates (Sparkle) and a DMG for the first install.
step "ZIP and DMG"
ZIP="$OUT/NoteTaker-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
DMG="$OUT/NoteTaker-$VERSION.dmg"
STAGE="$OUT/dmg"
mkdir -p "$STAGE" && ditto "$APP" "$STAGE/$APP_NAME.app" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Notulist $VERSION" -srcfolder "$STAGE" -fs APFS -format ULFO -ov "$DMG" -quiet
rm -rf "$STAGE"
codesign --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE_NAME" --wait \
  --output-format json > "$OUT/notarize-dmg.json" || true
grep -q '"status" *: *"Accepted"' "$OUT/notarize-dmg.json" || fail "notarization of the DMG was not accepted: see $OUT/notarize-dmg.json"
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

shasum -a 256 "$ZIP" "$DMG" > "$OUT/SHA256SUMS"
step "Done: $DMG and $ZIP (build $BUILD). Next: make appcast, then scripts/publish.sh $VERSION"
