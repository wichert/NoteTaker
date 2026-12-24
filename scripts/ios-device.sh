#!/bin/sh
# Prints the UDID of the physical iPhone or iPad to use (ADR 0011, docs/release/base-iphone.md):
# IOS_DEVICE if set (it must be connected), else the first connected, paired iOS device with
# Developer Mode on. Without one, it says how to get one ready and fails. Mirrors
# scripts/ios-simulator.sh.
set -eu
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# IOS_DEVICES_JSON=<file>: a saved `devicectl list devices --json-output` to read instead (tests).
if [ -n "${IOS_DEVICES_JSON:-}" ]; then
  json="$IOS_DEVICES_JSON"
else
  json="$(mktemp "${TMPDIR:-/tmp}/ios-device.XXXXXX")"
  trap 'rm -f "$json"' EXIT
  xcrun devicectl list devices --json-output "$json" >/dev/null 2>&1 ||
    fail "devicectl could not list devices (Xcode 15 or later, xcode-select pointing at it)"
fi

# Every physical iOS device, one line each: udid, name, connected, paired, Developer Mode.
devices="$(python3 -I - "$json" <<'PY'
import json, sys
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    p = d.get("properties", {})
    hw, conn, state = p.get("hardware", {}), p.get("connection", {}), p.get("state", {})
    if hw.get("fidelity", hw.get("reality")) != "physical" or hw.get("platform") != "iOS":
        continue
    dev_mode = "enabled" in (state.get("developerModeStatus") or {}) or \
        d.get("deviceProperties", {}).get("developerModeStatus") == "enabled"
    print("\t".join([hw.get("udid", d.get("identifier", "")), state.get("name", hw.get("marketingName", "?")),
                     "connected" if conn.get("state") == "connected" else "not-connected",
                     conn.get("pairingState", "unpaired"), "devmode" if dev_mode else "no-devmode"]))
PY
)"

ready() { awk -F'\t' '$3 == "connected" && $4 == "paired" && $5 == "devmode"' ; }

if [ -n "${IOS_DEVICE:-}" ]; then
  line="$(printf '%s\n' "$devices" | awk -F'\t' -v id="$IOS_DEVICE" '$1 == id || $2 == id')"
  [ -n "$line" ] || fail "IOS_DEVICE=$IOS_DEVICE is not a known iPhone or iPad (xcrun devicectl list devices)"
  found="$(printf '%s\n' "$line" | ready)"
  [ -n "$found" ] ||
    fail "IOS_DEVICE=$IOS_DEVICE is not ready: $(printf '%s' "$line" | cut -f3-5 | tr '\t' ' ').
  Connect it (cable, or the same network once paired), unlock it, and turn on Developer Mode
  (Settings → Privacy & Security → Developer Mode)."
  [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" = 1 ] ||
    fail "IOS_DEVICE=$IOS_DEVICE is the name of more than one device. Give the UDID:
$(printf '%s\n' "$found" | awk -F'\t' '{ printf "  %s (%s)\n", $1, $2 }')"
  printf '%s\n' "$found" | cut -f1
  exit
fi

udid="$(printf '%s\n' "$devices" | ready | head -1 | cut -f1)"
if [ -z "$udid" ]; then
  known="$(printf '%s\n' "$devices" | awk -F'\t' 'NF { printf "  %s (%s): %s, %s, %s\n", $2, $1, $3, $4, $5 }')"
  fail "no iPhone or iPad is reachable.${known:+ Known devices:
$known}
  1. Connect it with a cable (or on the same network, once paired) and unlock it.
  2. Tap \"Trust\" on the phone and enter its passcode, the first time.
  3. Turn on Developer Mode: Settings → Privacy & Security → Developer Mode, then restart it.
  4. Check with: xcrun devicectl list devices (its state should be \"connected\").
  Or name one with IOS_DEVICE=<udid>."
fi
echo "$udid"
