#!/bin/bash
# The sync trial (README.md). Builds in build/sync-trial.
#   run.sh check         compiles both apps, unsigned: no account needed
#   run.sh local         two copies on this Mac, without iCloud: does the recorder check work at all?
#   run.sh mac-check [args]  Mac app without iCloud, for the recorder check only: no account needed
#   run.sh mac [args]    signed Mac app with iCloud, opened with args
#   run.sh ios [args]    the same on the connected iPhone (IOS_DEVICE=<udid> to pick one)
#   run.sh report [name] fetches the iPhone's log and prints the tables (name: of `-LogName name.jsonl`;
#                        a second name if the Mac's log has another one)
# mac and ios let Xcode register the trial's app ID and the iCloud container with the team.
set -euo pipefail
export SYNC_TRIAL_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SYNC_TRIAL_DIR/../../.."
OUT=build/sync-trial
ID=biz.simplon.notetaker.synctrial
mkdir -p "$OUT"

build() { # platform, destination, settings…
  local platform="$1" destination="$2"; shift 2
  xcodebuild build -quiet -project "$OUT/SyncTrial.xcodeproj" -scheme "SyncTrial-$platform" \
    -destination "$destination" -derivedDataPath "$OUT/dd-$platform${KIND:-}" "$@"
}
project() { xcodegen generate --quiet --spec "$SYNC_TRIAL_DIR/project.yml" --project "$OUT" --project-root "$SYNC_TRIAL_DIR"; }
unsigned_mac() { build macOS 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual; }
signed() { # platform, destination
  # A folder of its own, so a local copy that is running isn't replaced.
  KIND=-signed build "$1" "$2" -allowProvisioningUpdates SYNC_TRIAL_CLOUD=YES \
    "CODE_SIGN_ENTITLEMENTS=$SYNC_TRIAL_DIR/$1.entitlements"
}
# A paired phone on the network only counts as connected once something talks to it.
phone() {
  [ -z "${IOS_DEVICE:-}" ] || xcrun devicectl device info lockState --device "$IOS_DEVICE" >/dev/null 2>&1 || true
  ./scripts/ios-device.sh
}
MAC_APP="$OUT/dd-macOS/Build/Products/Debug/SyncTrial.app"

case "${1:-}" in
check)
  project
  unsigned_mac & mac=$!
  build iOS 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO & ios=$!
  wait $mac; wait $ios
  echo "both compile" ;;
local)
  project; unsigned_mac
  rm -f ~/Library/Logs/SyncTrial/local-{a,b}.jsonl
  # RECORD_FOR=8: starts and stops all the time. LOOK_EVERY=3: seconds between looks.
  "$MAC_APP/Contents/MacOS/SyncTrial" -TrialDevice local-a -LogName local-a.jsonl -Record YES -RecordFor "${RECORD_FOR:-0}" & a=$!
  "$MAC_APP/Contents/MacOS/SyncTrial" -TrialDevice local-b -LogName local-b.jsonl -Look YES -LookEvery "${LOOK_EVERY:-3}" -MaxAge "${MAX_AGE:-0}" & b=$!
  trap 'kill $a $b 2>/dev/null || true' EXIT
  sleep "${SECONDS_TO_RUN:-40}"
  cat ~/Library/Logs/SyncTrial/local-{a,b}.jsonl ;;
mac-check)
  shift; project; unsigned_mac
  open -n "$MAC_APP" --args "$@" ;;
mac)
  shift; project; signed macOS 'platform=macOS'
  open -n "${MAC_APP/dd-macOS/dd-macOS-signed}" --args "$@" ;;
ios)
  shift; project
  device="$(phone)"
  signed iOS "id=$device"
  xcrun devicectl device install app --device "$device" "$OUT/dd-iOS-signed/Build/Products/Debug-iphoneos/SyncTrial.app"
  xcrun devicectl device process launch --terminate-existing --device "$device" "$ID" -- "$@" ;;
report)
  name="${2:-sync-trial}" mac="${3:-${2:-sync-trial}}"
  device="$(phone)"
  xcrun devicectl device copy from --device "$device" --domain-type appDataContainer --domain-identifier "$ID" \
    --source "Documents/$name.jsonl" --destination "$OUT/ios-$name.jsonl" >/dev/null
  python3 -I "$SYNC_TRIAL_DIR/report.py" "$OUT/ios-$name.jsonl" ~/Library/Logs/SyncTrial/"$mac"{,-cloud}.jsonl ;;
*) sed -n '2,11p' "$0"; exit 1 ;;
esac
