#!/bin/bash
# A Swift package's tests on an iOS simulator (ADR 0011).
#
#   scripts/ios-test.sh PACKAGE_PATH SCHEME
#
# The simulator is IOS_SIMULATOR (a UDID) if set, else the first iPhone of the newest iOS
# runtime installed. Without one, it says how to get one and fails. A test that hangs is stopped
# by xcodebuild's own time allowance instead of running until CI's job limit.
set -euo pipefail
package=$1
scheme=$2

simulator=${IOS_SIMULATOR:-$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devices = json.load(sys.stdin)["devices"]
def version(runtime):
    m = re.search(r"\.iOS-(\d+)-(\d+)", runtime)
    return (int(m[1]), int(m[2])) if m else None
for runtime in sorted((r for r in devices if version(r)), key=version, reverse=True):
    for device in devices[runtime]:
        if device["name"].startswith("iPhone"):
            print(device["udid"])
            sys.exit()
')}
if [ -z "$simulator" ]; then
    echo "error: no iPhone simulator. Install the iOS platform: xcodebuild -downloadPlatform iOS" >&2
    exit 1
fi

cd "$package"
xcodebuild test -scheme "$scheme" -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$(git rev-parse --show-toplevel)/build/DerivedData-ios" \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
    -maximum-test-execution-time-allowance 1200
