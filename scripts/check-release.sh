#!/bin/sh
# Checks a built Note Taker.app before it is notarized or published (scripts/release.sh).
#   scripts/check-release.sh APP [--unsigned]
# --unsigned: an ad-hoc signed build; the team and timestamp checks are skipped.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$1"
UNSIGNED=0
[ "${2:-}" = "--unsigned" ] && UNSIGNED=1
TEAM=RW4C3Y8FJF
problems=0
ok() { printf '  ok   %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*"; problems=$((problems + 1)); }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || true; }

# Signature: valid, deep, strict; hardened runtime on everything that runs.
if codesign --verify --deep --strict --verbose=1 "$APP" 2>/dev/null; then ok "signature verifies (deep, strict)"
else bad "codesign --verify --deep --strict fails"; fi
info="$(codesign -dvvv "$APP" 2>&1)"
printf '%s' "$info" | grep -q 'flags=.*runtime' && ok "hardened runtime" || bad "hardened runtime is off"
if [ "$UNSIGNED" = 0 ]; then
  printf '%s' "$info" | grep -q "^TeamIdentifier=$TEAM$" && ok "team $TEAM" || bad "not signed by team $TEAM"
  printf '%s' "$info" | grep -q '^Authority=Developer ID Application' && ok "Developer ID Application" || bad "not a Developer ID signature"
  printf '%s' "$info" | grep -q '^Timestamp=' && ok "secure timestamp" || bad "no secure timestamp (notarization needs one)"
fi

# Entitlements: the microphone and the calendar, nothing for debugging.
ents="$(codesign -d --entitlements :- "$APP" 2>/dev/null || true)"
printf '%s' "$ents" | grep -q 'com.apple.security.device.audio-input' && ok "microphone entitlement" || bad "no microphone entitlement"
printf '%s' "$ents" | grep -q 'com.apple.security.personal-information.calendars' && ok "calendar entitlement" || bad "no calendar entitlement"
if printf '%s' "$ents" | grep -q 'get-task-allow'; then bad "get-task-allow is set (a debug build)"; else ok "no get-task-allow"; fi
for e in com.apple.security.cs.disable-library-validation com.apple.security.cs.allow-unsigned-executable-memory com.apple.security.cs.allow-dyld-environment-variables; do
  printf '%s' "$ents" | grep -q "$e" && bad "unexpected entitlement $e"
done

# Sync (ADR 0012): in a release, iCloud and push in their Production environments, with a profile
# that allows them, or macOS doesn't start the app. Without one, nothing of it: also not the
# Info.plist's word that it's there, since CloudKit ends an app that lacks the entitlements.
entitlement() { printf '%s' "$ents" > "$APP.ents"; /usr/libexec/PlistBuddy -c "Print :$1" "$APP.ents" 2>/dev/null || true; rm -f "$APP.ents"; }
has() { # name, value: it is that, or a list with that
  entitlement "$1" | sed 's/^ *//' | grep -qxF -- "$2" && ok "$1: $2" || bad "$1 is not $2: '$(entitlement "$1" | xargs)'"
}
if [ "$UNSIGNED" = 0 ]; then
  [ "$(plist NoteTakerICloud)" = YES ] && ok "sync is on in this build" || bad "NoteTakerICloud is not YES: this build has no sync"
  [ "$(plist NoteTakerICloudEnvironment)" = Production ] && ok "sync remembers Production" || bad "NoteTakerICloudEnvironment is '$(plist NoteTakerICloudEnvironment)', not Production"
  has com.apple.developer.icloud-services CloudKit
  has com.apple.developer.icloud-container-identifiers iCloud.biz.simplon.notetaker
  has com.apple.developer.icloud-container-environment Production
  has com.apple.developer.aps-environment production
  if profile="$("$ROOT/scripts/mac-profile.py" "$APP/Contents/embedded.provisionprofile" 2>&1)"; then ok "provisioning profile $profile"
  else bad "$profile"; fi
else
  [ "$(plist NoteTakerICloud)" = NO ] && ok "no sync in this build" || bad "NoteTakerICloud is '$(plist NoteTakerICloud)' in a build without iCloud entitlements"
  if printf '%s' "$ents" | grep -q 'com.apple.developer'; then bad "iCloud or push entitlements in an unsigned build (macOS won't start it)"; else ok "no iCloud entitlements"; fi
fi

# Everything nested is signed with the same team, and what runs on its own (apps, XPC services,
# helper tools such as Sparkle's Autoupdate) has the hardened runtime. Symlinks are skipped.
nested_failed=0
{
  find "$APP/Contents" -type d \( -name '*.app' -o -name '*.xpc' -o -name '*.framework' \)
  find "$APP/Contents" -type f -perm +111 ! -path "*/Contents/MacOS/$(plist CFBundleExecutable)" -print |
    while IFS= read -r f; do file -b "$f" | grep -q Mach-O && echo "$f"; done
} > "$APP.nested"
count=0
while IFS= read -r nested; do
  count=$((count + 1))
  n="$(codesign -dvvv "$nested" 2>&1 || true)"
  name="${nested#"$APP"/Contents/}"
  if [ "$UNSIGNED" = 0 ] && ! printf '%s' "$n" | grep -q "^TeamIdentifier=$TEAM$"; then
    echo "  FAIL $name is not signed by team $TEAM"; nested_failed=1
  fi
  case "$nested" in
    *.framework) ;;
    *) printf '%s' "$n" | grep -q 'flags=.*runtime' || { echo "  FAIL $name has no hardened runtime"; nested_failed=1; } ;;
  esac
done < "$APP.nested"
rm -f "$APP.nested"
if [ "$nested_failed" = 1 ]; then problems=$((problems + 1)); else ok "nested code signed alike ($count items)"; fi

# Info.plist: versions, the microphone, Mac sound and calendar prompts, updates.
[ -n "$(plist CFBundleShortVersionString)" ] && ok "version $(plist CFBundleShortVersionString) ($(plist CFBundleVersion))" || bad "no version"
[ "$(plist CFBundleIdentifier)" = biz.simplon.notetaker ] && ok "bundle id" || bad "bundle id is $(plist CFBundleIdentifier)"
[ -n "$(plist NSMicrophoneUsageDescription)" ] && ok "microphone prompt" || bad "no NSMicrophoneUsageDescription"
[ -n "$(plist NSAudioCaptureUsageDescription)" ] && ok "Mac sound prompt" || bad "no NSAudioCaptureUsageDescription"
[ -n "$(plist NSCalendarsFullAccessUsageDescription)" ] && ok "calendar prompt" || bad "no NSCalendarsFullAccessUsageDescription"
[ -n "$(plist NSLocalNetworkUsageDescription)" ] && plist NSBonjourServices | grep -qwF _notulist-rec._tcp && ok "nearby devices prompt" || bad "no NSLocalNetworkUsageDescription, or no _notulist-rec._tcp in NSBonjourServices"
if [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
  feed="$(plist SUFeedURL)"; key="$(plist SUPublicEDKey)"
  [ "$feed" = https://github.com/wichert/NoteTaker/releases/latest/download/appcast.xml ] && ok "update feed $feed" ||
    bad "SUFeedURL is '$feed': installed copies would look for updates there"
  # Sparkle doesn't start with the first and without the second.
  [ "$(plist SURequireSignedFeed)" = true ] && [ "$(plist SUVerifyUpdateBeforeExtraction)" = true ] && ok "only signed feeds" ||
    bad "SURequireSignedFeed and SUVerifyUpdateBeforeExtraction are not both true"
  if [ -n "$key" ]; then ok "update signing key"
  elif [ "$UNSIGNED" = 1 ]; then echo "  note no SUPublicEDKey yet: this build never looks for updates"
  else bad "no SUPublicEDKey (run generate_keys, docs/release.md)"; fi
fi

# The Rust core exports only its UniFFI entry points (ADR 0002).
lib="$ROOT/stt/apple/SttKit/SttCoreFFI.xcframework/macos-arm64/libstt_ffi.a"
if [ -f "$lib" ]; then
  other="$(nm -gU "$lib" 2>/dev/null | awk 'NF==3 {print $3}' | grep -v -e '^_uniffi_' -e '^_ffi_stt_core_' | head -3 || true)"
  [ -z "$other" ] && ok "libstt_ffi exports only UniFFI symbols" || bad "libstt_ffi exports other symbols: $other"
fi
lipo -archs "$APP/Contents/MacOS/$(plist CFBundleExecutable)" | grep -q arm64 && ok "arm64" || bad "no arm64 slice"

[ "$problems" = 0 ] || { echo "check-release: $problems problem(s)"; exit 1; }
echo "check-release: all checks passed"
