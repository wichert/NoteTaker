#!/bin/sh
# Builds the iPhone and iPad app for TestFlight: archive, export (an IPA signed for App Store
# Connect), checks. Output: build/release-ios/<version>/. Uploads only with --upload, after asking.
#
#   scripts/release-ios.sh             a signed IPA, checked; it stays on this Mac
#   scripts/release-ios.sh --upload    the same, then validated by App Store Connect and, after a
#                                      y/N question, uploaded to TestFlight
#   scripts/release-ios.sh --unsigned  build and check without signing (CI); no IPA
#
# For CI, with --unsigned only: CORE_BUILT=1 uses the Rust core that is already built, and
# COMPILATION_CACHE=FOLDER takes compiled files from Xcode's compilation cache in FOLDER. A signed
# release always builds everything itself.
#
# Signing is automatic for team RW4C3Y8FJF: Xcode may register the two bundle IDs and make the
# profiles and a distribution certificate in the team's developer account.
#
# One-time setup (docs/release.md): the app record in App Store Connect, and an App Store Connect API
# key: ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8, named by the environment variables
# ASC_KEY_ID and ASC_ISSUER_ID. --upload needs the key; without one, signing uses the account in
# Xcode's settings.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEAM=RW4C3Y8FJF
PROJECT="$ROOT/apps/apple/NoteTaker.xcodeproj"
SCHEME=NoteTaker-iOS
APP_NAME="Note Taker"
UNSIGNED=0
UPLOAD=0

step() { printf '\n== %s\n' "$*"; }
fail() { printf '\nrelease-ios: %s\n' "$*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --unsigned) UNSIGNED=1 ;;
    --upload) UPLOAD=1 ;;
    *) fail "unknown option $arg (usage: scripts/release-ios.sh [--unsigned | --upload])" ;;
  esac
done
[ "$UNSIGNED$UPLOAD" != 11 ] || fail "an unsigned build can't be uploaded"

# 1. The tree, the version and the key.
cd "$ROOT"
if [ "$UNSIGNED" = 0 ] && [ -n "$(git status --porcelain)" ]; then
  fail "the working tree has changes; commit or stash them first (a release is built from a commit)"
fi
# The build number is the commit count, and App Store Connect wants each upload's higher than the
# last one's. A branch has more commits than main has after it is squashed into it.
if [ "$UPLOAD" = 1 ] && ! git merge-base --is-ancestor HEAD origin/main; then
  fail "upload from main only: this commit is not on origin/main. The build number is the commit count, and
  a number from a branch would block the uploads from main after it (docs/release.md)"
fi
# The build number is the commit count, so a checkout needs its whole history (CI's is one commit).
if [ "$UNSIGNED" = 0 ] && [ "$(git rev-parse --is-shallow-repository)" = true ]; then
  fail "this checkout doesn't have the whole history, so the build number would be too low (git fetch --unshallow)"
fi
BUILD="$(git rev-list --count HEAD)"
VERSION="$(sed -n 's/^MARKETING_VERSION = \([0-9][0-9.]*\).*/\1/p' "$ROOT/apps/apple/Config/Version.xcconfig")"
[ -n "$VERSION" ] || fail "no MARKETING_VERSION in apps/apple/Config/Version.xcconfig"

KEY=""
if [ "$UNSIGNED" = 0 ] && [ -n "${ASC_KEY_ID:-}" ]; then
  [ -n "${ASC_ISSUER_ID:-}" ] || fail "ASC_KEY_ID is set, but ASC_ISSUER_ID is not (docs/release.md)"
  KEY="$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8"
  [ -f "$KEY" ] || fail "no App Store Connect API key at $KEY (docs/release.md)"
fi
if [ "$UPLOAD" = 1 ] && [ -z "$KEY" ]; then
  fail "--upload needs an App Store Connect API key: set ASC_KEY_ID and ASC_ISSUER_ID, with the key at
  ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8 (docs/release.md)"
fi

OUT="$ROOT/build/release-ios/$VERSION"
[ "$UNSIGNED" = 1 ] && OUT="$ROOT/build/release-ios/$VERSION-unsigned"
rm -rf "$OUT" && mkdir -p "$OUT"
step "Note Taker for iPhone and iPad $VERSION (build $BUILD) from $(git rev-parse --short HEAD) → $OUT"

# 2. Build.
if [ "$UNSIGNED" = 1 ] && [ "${CORE_BUILT:-0}" = 1 ]; then
  step "Rust core: already built"
else
  step "Rust core (release)"
  PROFILE=release REQUIRE_IOS=1 "$ROOT/scripts/build-apple-core.sh"
fi

step "Archive"
ARCHIVE="$OUT/NoteTaker-iOS.xcarchive"
if [ "$UNSIGNED" = 1 ]; then
  ICLOUD=NO
  set -- CODE_SIGNING_ALLOWED=NO
  [ -z "${COMPILATION_CACHE:-}" ] ||
    set -- "$@" COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$COMPILATION_CACHE"
else
  # With iCloud and push for sync (ADR 0012); the export makes both Production.
  ICLOUD=YES
  set -- -allowProvisioningUpdates
  [ -z "$KEY" ] || set -- "$@" -authenticationKeyPath "$KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID"
fi
xcodebuild archive -project "$PROJECT" -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
  -derivedDataPath "$ROOT/build/DerivedData-iosapp" \
  CURRENT_PROJECT_VERSION="$BUILD" CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM" NOTETAKER_ICLOUD="$ICLOUD" "$@" -quiet
APP="$ARCHIVE/Products/Applications/$APP_NAME.app"
[ -d "$APP" ] || fail "the archive has no $APP_NAME.app"
built="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' "$APP/Info.plist" | xargs)"
[ "$built" = "$VERSION $BUILD" ] || fail "the archive is version $built, not $VERSION $BUILD"

if [ "$UNSIGNED" = 1 ]; then
  step "Checks"
  "$ROOT/scripts/check-release-ios.sh" "$APP" --unsigned
  step "Stopped before signing (--unsigned). Built and checked: $APP"
  exit 0
fi

step "Export"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" \
  -exportOptionsPlist "$ROOT/apps/apple/ExportOptions-iOS.plist" "$@" -quiet
IPA="$OUT/NoteTaker-$VERSION-$BUILD.ipa"
set -- "$OUT"/export/*.ipa
[ $# = 1 ] && [ -f "$1" ] || fail "the export produced no IPA"
mv "$1" "$IPA"

# 3. Checks before anything leaves this Mac.
step "Checks"
"$ROOT/scripts/check-release-ios.sh" "$IPA"
shasum -a 256 "$IPA" > "$OUT/SHA256SUMS"

if [ "$UPLOAD" = 0 ]; then
  step "Done: $IPA (nothing uploaded). Next, for TestFlight: make ios-upload"
  exit 0
fi

# 4. App Store Connect. altool finds the key by its ID in ~/.appstoreconnect/private_keys.
step "Validate with App Store Connect"
xcrun altool --validate-app "$IPA" --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID" ||
  fail "App Store Connect does not accept this build (above); nothing uploaded"

printf '\nUpload Notulist %s (build %s) to TestFlight? [y/N] ' "$VERSION" "$BUILD"
read -r answer || answer=""
[ "$answer" = y ] || { echo "release-ios: nothing uploaded"; exit 1; }
step "Upload"
xcrun altool --upload-package "$IPA" --api-key "$ASC_KEY_ID" --api-issuer "$ASC_ISSUER_ID" ||
  fail "the upload failed (above)"
step "Uploaded $VERSION (build $BUILD). TestFlight shows it once App Store Connect has processed it."
