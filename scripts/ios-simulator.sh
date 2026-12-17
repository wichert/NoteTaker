#!/bin/bash
# Prints the UDID of the iPhone simulator to use (ADR 0011): IOS_SIMULATOR if set, else the first
# iPhone of the newest iOS runtime installed. Without one, it says how to get one and fails.
set -euo pipefail
if [ -n "${IOS_SIMULATOR:-}" ]; then
    echo "$IOS_SIMULATOR"
    exit
fi
simulator=$(xcrun simctl list devices available -j | python3 -c '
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
')
if [ -z "$simulator" ]; then
    echo "error: no iPhone simulator. Install the iOS platform: xcodebuild -downloadPlatform iOS" >&2
    exit 1
fi
echo "$simulator"
