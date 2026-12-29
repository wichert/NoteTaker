#!/bin/bash
# Tries out on iCloud itself what sync counts on (SyncTransportCheck, ADR 0012): `apple-eval cloud`,
# signed as an app with iCloud. It uses the iCloud account of this Mac, in CloudKit's Development
# environment, in zones of its own that it removes again; the app's data isn't touched.
#
#   check.sh                   the check
#   check.sh --remove PREFIX   removes the zones the app made with `-ICloudZones PREFIX` instead
#
# It also makes the container's record types and the fields they use there, which have to exist
# before the schema goes to Production (docs/release.md).
#
# Signing: any development profile for this Mac with the container, of this app or another of the
# team. `make app-run-icloud` makes one. This script changes nothing in the developer account.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
OUT=build/cloud-check
APP="$OUT/CloudCheck.app"
CONTAINER=iCloud.biz.simplon.notetaker

swift build -c release --package-path apps/apple/Tools/apple-eval >&2
BIN="$(swift build -c release --package-path apps/apple/Tools/apple-eval --show-bin-path)"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS"
cp "$BIN/apple-eval" "$APP/Contents/MacOS/"

# The profile, and with it the Info.plist, the entitlements and the certificate that match it.
python3 -I - "$OUT" "$APP" "$CONTAINER" <<'PY'
import datetime, glob, hashlib, os, plistlib, shutil, subprocess, sys
out, app, container = sys.argv[1:]
mine = subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True).stdout
hardware = subprocess.run(["system_profiler", "SPHardwareDataType"], capture_output=True, text=True).stdout
folders = ["~/Library/Developer/Xcode/UserData/Provisioning Profiles", "~/Library/MobileDevice/Provisioning Profiles"]
for path in sorted(p for f in folders for p in glob.glob(os.path.expanduser(f) + "/*.provisionprofile")):
    p = plistlib.loads(subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True, check=True).stdout)
    e = p["Entitlements"]
    identity = next((h for h in (hashlib.sha1(c).hexdigest().upper() for c in p["DeveloperCertificates"]) if h in mine), None)
    if (container in e.get("com.apple.developer.icloud-container-identifiers", []) and identity
            and "Development" in e.get("com.apple.developer.icloud-container-environment", [])
            and any(d in hardware for d in p.get("ProvisionedDevices", []))
            and p["ExpirationDate"] > datetime.datetime.now()):
        break
else:
    sys.exit(f"cloud check: no development profile for this Mac with {container}. `make app-run-icloud` makes one.")
app_id, team = e["com.apple.application-identifier"], e["com.apple.developer.team-identifier"]
if app_id.endswith("*"): sys.exit("cloud check: the profile is a wildcard, which can't have iCloud")
shutil.copy(path, app + "/Contents/embedded.provisionprofile")
with open(app + "/Contents/Info.plist", "wb") as f:
    plistlib.dump({"CFBundleIdentifier": app_id[len(team) + 1:], "CFBundleExecutable": "apple-eval", "CFBundleName": "CloudCheck",
                   "CFBundlePackageType": "APPL", "LSUIElement": True, "NoteTakerICloud": "YES"}, f)
with open(out + "/check.entitlements", "wb") as f:
    plistlib.dump({"com.apple.application-identifier": app_id, "com.apple.developer.team-identifier": team,
                   "com.apple.developer.icloud-services": ["CloudKit"],
                   "com.apple.developer.icloud-container-identifiers": [container],
                   "com.apple.developer.icloud-container-environment": "Development"}, f)
open(out + "/identity", "w").write(identity)
print("Signed with the profile " + p["Name"], file=sys.stderr)
PY
codesign --force --options runtime --sign "$(cat "$OUT/identity")" --entitlements "$OUT/check.entitlements" "$APP"

# Launched as an app: as a command, macOS doesn't give it the entitlements' rights.
: > "$OUT/log"
open -W -n --stderr "$PWD/$OUT/log" "$APP" --args cloud "$@" || true
cat "$OUT/log"
grep -q "all as sync expects" "$OUT/log"
