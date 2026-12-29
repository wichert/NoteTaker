#!/bin/sh
# Checks a built iPhone and iPad app before it goes to TestFlight (scripts/release-ios.sh).
#   scripts/check-release-ios.sh APP_OR_IPA [--unsigned]
# --unsigned: a build without a signature; the signature, profile and entitlement checks are skipped.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${1:?usage: scripts/check-release-ios.sh APP_OR_IPA [--unsigned]}"
UNSIGNED=0
case "${2:-}" in
  "") ;;
  --unsigned) UNSIGNED=1 ;;
  *) echo "check-release-ios: unknown option $2" >&2; exit 1 ;;
esac
TEAM=RW4C3Y8FJF
BUNDLE_ID=biz.simplon.notetaker
TMP="$(mktemp -d "${TMPDIR:-/tmp}/check-release-ios.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
problems=0
ok() { printf '  ok   %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*"; problems=$((problems + 1)); }
# The value of a key in a plist; empty when it is missing.
value() { [ ! -s "$1" ] || /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

[ -e "$TARGET" ] || { echo "check-release-ios: no $TARGET" >&2; exit 1; }
case "$TARGET" in
  *.ipa)
    ditto -x -k "$TARGET" "$TMP/ipa"
    set -- "$TMP"/ipa/Payload/*.app
    [ $# = 1 ] && [ -d "$1" ] || { echo "check-release-ios: not one app in $TARGET" >&2; exit 1; }
    APP="$1" ;;
  *) APP="${TARGET%/}" ;;
esac
INFO="$APP/Info.plist"
[ -f "$INFO" ] || { echo "check-release-ios: no Info.plist in $APP" >&2; exit 1; }
plist() { value "$INFO" "$1"; }

# The app: what it is, its versions, and the keys App Store Connect and the system go by.
version="$(plist CFBundleShortVersionString)"; build="$(plist CFBundleVersion)"
[ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] && ok "bundle id" || bad "bundle id is $(plist CFBundleIdentifier)"
[ -n "$version" ] && [ -n "$build" ] && ok "version $version ($build)" || bad "no version"
[ "$(plist ITSAppUsesNonExemptEncryption)" = false ] && ok "export compliance: no non-exempt encryption" || bad "ITSAppUsesNonExemptEncryption is not false (TestFlight would ask with every build)"
[ -n "$(plist NSMicrophoneUsageDescription)" ] && ok "microphone prompt" || bad "no NSMicrophoneUsageDescription"
[ -n "$(plist NSCalendarsFullAccessUsageDescription)" ] && ok "calendar prompt" || bad "no NSCalendarsFullAccessUsageDescription"
[ -n "$(plist NSLocalNetworkUsageDescription)" ] && plist NSBonjourServices | grep -qwF _notulist-rec._tcp && ok "nearby devices prompt" || bad "no NSLocalNetworkUsageDescription, or no _notulist-rec._tcp in NSBonjourServices"
plist UIBackgroundModes | grep -qw remote-notification && ok "background mode: remote-notification" || bad "UIBackgroundModes has no remote-notification (iCloud's changes would come late)"
plist UIBackgroundModes | grep -qw audio && ok "background mode: audio" || bad "UIBackgroundModes has no audio (a recording would stop with the screen locked)"
plist BGTaskSchedulerPermittedIdentifiers | grep -qF "$BUNDLE_ID.finish.*" && ok "background task identifiers" || bad "BGTaskSchedulerPermittedIdentifiers has no $BUNDLE_ID.finish.*"
[ "$(plist NSSupportsLiveActivities)" = true ] && ok "Live Activities" || bad "NSSupportsLiveActivities is not true"
[ "$(plist UIApplicationSceneManifest:UIApplicationSupportsMultipleScenes)" = false ] && ok "one window" || bad "UIApplicationSupportsMultipleScenes is not false"
[ -n "$(plist CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName)" ] && [ -f "$APP/Assets.car" ] && ok "app icon" || bad "no app icon from the asset catalog"
/usr/libexec/PlistBuddy -c "Print :UILaunchScreen" "$INFO" >/dev/null 2>&1 && ok "launch screen" || bad "no UILaunchScreen"

# An iPad app that shares the screen must turn all four ways, or ask for the whole screen.
ipad="$(plist UISupportedInterfaceOrientations~ipad)"
[ -n "$ipad" ] || ipad="$(plist UISupportedInterfaceOrientations)"
missing=""
for o in Portrait PortraitUpsideDown LandscapeLeft LandscapeRight; do
  printf '%s\n' "$ipad" | grep -qw "UIInterfaceOrientation$o" || missing="$missing $o"
done
if [ -z "$missing" ]; then ok "iPad: all four orientations"
elif [ "$(plist UIRequiresFullScreen)" = true ]; then ok "iPad: full screen only"
else bad "iPad: no UIRequiresFullScreen, and these orientations are missing:$missing"; fi

# The Live Activity's extension: embedded once, with the app's versions.
find "$APP" -name '*.appex' -type d > "$TMP/extensions"
count="$(wc -l < "$TMP/extensions" | tr -d ' ')"
EXT="$(head -1 "$TMP/extensions")"
if [ "$count" = 1 ] && [ "$(dirname "$EXT")" = "$APP/PlugIns" ]; then
  ok "one extension, in PlugIns"
  id="$(value "$EXT/Info.plist" CFBundleIdentifier)"
  [ "$id" = "$BUNDLE_ID.activity" ] && ok "extension bundle id" || bad "the extension's bundle id is $id"
  point="$(value "$EXT/Info.plist" NSExtension:NSExtensionPointIdentifier)"
  [ "$point" = com.apple.widgetkit-extension ] && ok "a widget extension" || bad "the extension point is $point"
  ev="$(value "$EXT/Info.plist" CFBundleShortVersionString)"; eb="$(value "$EXT/Info.plist" CFBundleVersion)"
  [ "$ev" = "$version" ] && [ "$eb" = "$build" ] && ok "extension version is the app's" || bad "the extension is $ev ($eb), the app $version ($build)"
else
  bad "expected one extension in PlugIns, found $count"
fi

# All code in the app: for devices only, and no Sparkle (iOS updates through TestFlight).
find "$APP" -type f | while IFS= read -r f; do
  if file -b "$f" | grep -q Mach-O; then printf '%s\n' "$f"; fi
done > "$TMP/code"
[ -s "$TMP/code" ] || bad "no executable code in the app"
while IFS= read -r f; do
  name="${f#"$APP"/}"
  archs="$(lipo -archs "$f" | xargs)"
  platforms="$(xcrun vtool -show-build "$f" | awk '$1 == "platform" {print $2}' | sort -u | xargs)"
  if [ "$archs" = arm64 ] && [ "$platforms" = IOS ]; then ok "$name: arm64, for devices"
  else bad "$name: architectures '$archs', platforms '$platforms' (expected arm64, IOS)"; fi
  if otool -L "$f" | grep -qi sparkle; then bad "$name links Sparkle"; fi
  # The measuring mode (eval/ios) is for Debug builds. By a type's name: the optimizer leaves no
  # trace of a string as short as its launch argument's.
  if strings -a "$f" | grep 'MeasuringRun' >/dev/null; then bad "$name has the measuring mode (a Debug build)"; fi
done < "$TMP/code"
if [ -n "$(find "$APP" -iname '*sparkle*')" ] || [ -n "$(plist SUFeedURL)" ]; then bad "Sparkle is in the app"; else ok "no Sparkle"; fi

# Privacy manifests: App Store Connect refuses a build that uses a required-reason API its bundle
# doesn't declare. Apple's list ("Describing use of required reason API"), as C functions and
# constants, Swift's names for the same, and Objective-C selectors. Each category is one line:
# name, the reasons Apple defines for it (it refuses any other), imported symbols, selectors.
cat > "$TMP/apis" <<'LIST'
FileTimestamp DDA9.1|C617.1|3B52.1|0A2A.1 _(stat|fstat|fstatat|lstat|getattrlist|fgetattrlist|getattrlistat|getattrlistbulk)(\$INODE64)?$|_NSFile(CreationDate|ModificationDate)$|_NSURL(CreationDate|ContentModificationDate)Key$|URLResourceValuesV[0-9]+(creationDate|contentModificationDate) (fileCreationDate|fileModificationDate)
SystemBootTime 35F9.1|8FFB.1|3D61.1 _mach_absolute_time$ systemUptime
DiskSpace 85F4.1|E174.1|7D9E.1|B728.1 _(statfs|statvfs|fstatfs|fstatvfs|getattrlist|fgetattrlist|getattrlistat)(\$INODE64)?$|_NSURLVolume(AvailableCapacity|AvailableCapacityForImportantUsage|AvailableCapacityForOpportunisticUsage|TotalCapacity)Key$|_NSFileSystem(Free)?Size$|URLResourceValuesV[0-9]+volume(AvailableCapacity|TotalCapacity) -
ActiveKeyboards 3EC4.1|54BD.1 - activeInputModes
UserDefaults CA92.1|1C8F.1|C56D.1|AC6B.1 _OBJC_CLASS_\$_NSUserDefaults$|7SwiftUI10AppStorage -
LIST
while IFS= read -r f; do
  name="${f#"$APP"/}"
  manifest="$(dirname "$f")/PrivacyInfo.xcprivacy"
  nm -u "$f" | awk '{print $NF}' > "$TMP/symbols"
  otool -v -s __TEXT __objc_methname "$f" | awk '{print $NF}' > "$TMP/selectors"
  # The reasons the bundle declares: "<category> <number of reasons>" per line.
  : > "$TMP/declared"
  if [ -f "$manifest" ]; then
    plutil -lint -s "$manifest" || bad "$name: its PrivacyInfo.xcprivacy is not a valid plist"
    i=0
    while category="$(value "$manifest" "NSPrivacyAccessedAPITypes:$i:NSPrivacyAccessedAPIType")"; [ -n "$category" ]; do
      category="${category#NSPrivacyAccessedAPICategory}"
      allowed="$(awk -v c="$category" '$1 == c {print $2}' "$TMP/apis" | tr '|' '\n')"
      [ -n "$allowed" ] || bad "$name: PrivacyInfo.xcprivacy declares $category, which is not one of Apple's categories"
      reasons=0
      for reason in $(value "$manifest" "NSPrivacyAccessedAPITypes:$i:NSPrivacyAccessedAPITypeReasons" | sed '1d;$d'); do
        if printf '%s\n' "$allowed" | grep -qxF -- "$reason"; then reasons=$((reasons + 1))
        else bad "$name: PrivacyInfo.xcprivacy gives the reason $reason for $category, which Apple doesn't define"; fi
      done
      echo "$category $reasons" >> "$TMP/declared"
      i=$((i + 1))
    done
  fi
  while read -r category _ symbols selectors; do
    used="$( { grep -E -- "$symbols" "$TMP/symbols"; grep -xE -- "$selectors" "$TMP/selectors"; } | sort -u | head -4 | xargs || true)"
    reasons="$(awk -v c="$category" '$1 == c {print $2}' "$TMP/declared")"
    if [ -n "$used" ] && [ "${reasons:-0}" = 0 ]; then bad "$name uses $category ($used), and its bundle's PrivacyInfo.xcprivacy gives no reason"
    elif [ -n "$used" ]; then ok "$name: $category declared, $reasons reason(s)"
    elif [ -n "$reasons" ]; then echo "  note $name: $category is declared but not used"; fi
  done < "$TMP/apis"
done < "$TMP/code"
[ -f "$APP/PrivacyInfo.xcprivacy" ] && ok "privacy manifest" || bad "no PrivacyInfo.xcprivacy in the app"

# The Rust core exports only its UniFFI entry points (ADR 0002).
lib="$ROOT/stt/apple/SttKit/SttCoreFFI.xcframework/ios-arm64/libstt_ffi.a"
if [ -f "$lib" ]; then
  other="$(nm -gU "$lib" 2>/dev/null | awk 'NF==3 {print $3}' | grep -v -e '^_uniffi_' -e '^_ffi_stt_core_' | head -3 || true)"
  [ -z "$other" ] && ok "libstt_ffi (iOS) exports only UniFFI symbols" || bad "libstt_ffi (iOS) exports other symbols: $other"
fi

# Whether sync is there has to fit the entitlements: without them, CloudKit ends the app.
sync=YES; [ "$UNSIGNED" = 0 ] || sync=NO
[ "$(plist NoteTakerICloud)" = "$sync" ] && ok "sync in this build: $sync" || bad "NoteTakerICloud is '$(plist NoteTakerICloud)', not $sync"

[ "$(plist NoteTakerICloudEnvironment)" = Production ] && ok "sync remembers Production" || bad "NoteTakerICloudEnvironment is '$(plist NoteTakerICloudEnvironment)', not Production"

# The signature: App Store distribution by our team, nothing for debugging.
if [ "$UNSIGNED" = 0 ]; then
  if codesign --verify --deep --strict "$APP" 2>/dev/null; then ok "signature verifies (deep, strict)"
  else bad "codesign --verify --deep --strict fails"; fi
  for b in "$APP" ${EXT:+"$EXT"}; do
    name="$(basename "$b")"
    info="$(codesign -dvvv "$b" 2>&1 || true)"
    printf '%s\n' "$info" | grep -q "^TeamIdentifier=$TEAM$" && ok "$name: team $TEAM" || bad "$name is not signed by team $TEAM"
    printf '%s\n' "$info" | grep -qE '^Authority=(Apple|iPhone) Distribution' && ok "$name: Apple Distribution" || bad "$name is not signed for distribution: $(printf '%s\n' "$info" | sed -n 's/^Authority=\([^:]*\).*/\1/p' | head -1)"
    codesign -d --entitlements - --xml "$b" > "$TMP/entitlements.plist" 2>/dev/null || true
    [ "$(value "$TMP/entitlements.plist" get-task-allow)" = true ] && bad "$name: get-task-allow is set (a development build)" || ok "$name: no get-task-allow"
    id="$(value "$TMP/entitlements.plist" application-identifier)"
    [ "$id" = "$TEAM.$(value "$b/Info.plist" CFBundleIdentifier)" ] && ok "$name: application identifier" || bad "$name: its application identifier is '$id'"
    # Sync (ADR 0012), in the app only: iCloud and push, in their Production environments.
    [ "$b" = "$APP" ] && for pair in com.apple.developer.icloud-services=CloudKit \
      com.apple.developer.icloud-container-identifiers=iCloud.biz.simplon.notetaker \
      com.apple.developer.icloud-container-environment=Production aps-environment=production; do
      have="$(value "$TMP/entitlements.plist" "${pair%%=*}")"
      printf '%s\n' "$have" | sed 's/^ *//' | grep -qxF -- "${pair#*=}" && ok "$name: ${pair%%=*} ${pair#*=}" ||
        bad "$name: ${pair%%=*} is not ${pair#*=}: '$(printf '%s' "$have" | xargs)'"
    done
    if security cms -D -i "$b/embedded.mobileprovision" > "$TMP/profile.plist" 2>/dev/null; then
      if [ -n "$(value "$TMP/profile.plist" ProvisionedDevices)" ] || [ -n "$(value "$TMP/profile.plist" ProvisionsAllDevices)" ]; then
        bad "$name: its profile is not an App Store profile"
      else ok "$name: App Store profile, until $(value "$TMP/profile.plist" ExpirationDate)"; fi
    else bad "$name has no provisioning profile"; fi
  done
fi

[ "$problems" = 0 ] || { echo "check-release-ios: $problems problem(s)"; exit 1; }
echo "check-release-ios: all checks passed"
