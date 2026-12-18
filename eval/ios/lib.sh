# Shared by eval/ios/measure.sh, eval/ios/pull.sh and eval/crash/ios-kill-runs.sh (sourced, POSIX
# sh): the app's data container on an iOS simulator or a physical device, the same way for both.
# Paths in the container are relative to its root ("Documents/measure", "Library/Application
# Support/Note Taker"). On the simulator the container is a folder on this Mac; on a device each
# step is a `devicectl` call (docs/release/base-iphone.md).
BUNDLE=biz.simplon.notetaker
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MAC_MODELS="$HOME/Library/Application Support/Note Taker/Models"
APP_SUPPORT="Library/Application Support/Note Taker"
SCRIPT="${0##*/}"

step() { printf '\n== %s\n' "$*"; }
fail() { printf '\n%s: %s\n' "$SCRIPT" "$*" >&2; exit 1; }
now() { python3 -c 'import time; print(time.time())'; }

# A scratch folder of this run, removed at the end.
TMP_LIB="$(mktemp -d "${TMPDIR:-/tmp}/notetaker-ios.XXXXXX")"
# At the end of the script, however it ends: an app it launched is ended too. Left running it
# would keep its measuring arguments, with a test file for its microphone and a library apart
# from the person's, and iOS brings that same process back when the person opens the app.
cleanup() { quit_app; rm -rf "$TMP_LIB"; }
trap cleanup EXIT

# pick_target: the simulator (booted) or device of TARGET, in DEV. Once picked it stays the same:
# a build in between, or another phone coming or going, changes nothing.
pick_target() {
  if [ "$TARGET" = simulator ]; then
    DEV="$("$ROOT/scripts/ios-simulator.sh")" || exit 1
    export IOS_SIMULATOR="$DEV"
    xcrun simctl bootstatus "$DEV" -b >/dev/null 2>&1 || fail "the simulator $DEV does not boot"
  else
    DEV="$("$ROOT/scripts/ios-device.sh")" || exit 1
    export IOS_DEVICE="$DEV"
  fi
}

# target_init simulator|device: picks it (scripts/ios-simulator.sh or scripts/ios-device.sh) and
# checks that the app is installed. Sets TARGET, DEV and POLL (seconds between polls).
target_init() {
  TARGET=$1
  case "$TARGET" in
    simulator)
      pick_target
      POLL=1
      xcrun simctl get_app_container "$DEV" "$BUNDLE" app >/dev/null 2>&1 ||
        fail "Note Taker is not installed on the simulator $DEV. Build and install a Debug build:
  make ios-debug && xcrun simctl install $DEV \"build/DerivedData-iosapp/Build/Products/Debug-iphonesimulator/Note Taker.app\"
  (or run with --install)"
      CONTAINER="$(xcrun simctl get_app_container "$DEV" "$BUNDLE" data)"
      ;;
    device)
      pick_target
      POLL=5
      xcrun devicectl device info apps --device "$DEV" --bundle-id "$BUNDLE" --json-output "$TMP_LIB/apps.json" -q \
        >/dev/null 2>&1 || fail "devicectl could not list the apps on $DEV (is it unlocked?)"
      # Not by grep: the JSON repeats the command's arguments, the bundle ID among them.
      python3 -I -c '
import json, sys
apps = json.load(open(sys.argv[1])).get("result", {}).get("apps", [])
sys.exit(0 if any(a.get("bundleIdentifier") == sys.argv[2] for a in apps) else 1)' "$TMP_LIB/apps.json" "$BUNDLE" ||
        fail "Note Taker is not installed on the device $DEV: make ios-device (or run with --install)"
      ;;
    *) fail "unknown target $TARGET" ;;
  esac
}

# install_app: a Debug build of the app, installed on the target (moves the simulator's container).
# On a device `make ios-device` refuses while the app is busy (check_idle; FORCE=1 goes on).
install_app() {
  pick_target
  if [ "$TARGET" = simulator ]; then
    (cd "$ROOT" && make ios-debug) || fail "the Debug build failed"
    xcrun simctl install "$DEV" "$ROOT/build/DerivedData-iosapp/Build/Products/Debug-iphonesimulator/Note Taker.app" ||
      fail "simctl install failed"
  else
    (cd "$ROOT" && make ios-device) || fail "the device build or install failed"
  fi
}

# The simulator's data container (it moves with every install: target_init asks after one).
container() { [ -n "${CONTAINER:-}" ] && echo "$CONTAINER" || xcrun simctl get_app_container "$DEV" "$BUNDLE" data; }

dc_files() { # devicectl copy|info for the app's data container: dc_files COMMAND...
  xcrun devicectl device "$@" --device "$DEV" --domain-type appDataContainer --domain-identifier "$BUNDLE" -q
}

# push LOCAL REL: a file or folder into the container at REL (a folder replaces what is there).
push() {
  if [ "$TARGET" = simulator ]; then
    c="$(container)"
    mkdir -p "$(dirname "$c/$2")"
    if [ -d "$1" ]; then
      rm -rf "${c:?}/$2" && cp -R "$1" "$c/$2"
    elif ! cmp -s "$1" "$c/$2"; then
      cp "$1" "$c/$2"
    fi
  else
    # devicectl skips files that have not changed.
    # A folder is merged into what is there. NEVER pass devicectl --remove-existing-content: it
    # clears the app's WHOLE container (recordings, contexts, models), not the destination folder.
    dc_files copy to --source "$1" --destination "$2" >/dev/null ||
      fail "could not copy $1 to $2 on the device"
  fi
}

# pull REL LOCAL: a file or folder out of the container (LOCAL is replaced). Fails with 1 if it
# isn't there, with 2 if the device did not answer or the copy failed.
pull() {
  rm -rf "$2"
  if [ "$TARGET" = simulator ]; then
    c="$(container)"
    [ -e "$c/$1" ] || return 1
    cp -R "$c/$1" "$2" || return 2
  else
    for attempt in 1 2 3; do
      dc_files copy from --source "$1" --destination "$2" >/dev/null 2>&1 && return 0
      rm -rf "$2"
      there "$1" || return $?
    done
    return 2
  fi
}

# cat_file REL: a small file's text; nothing if it isn't there. Fails if the device did not answer.
cat_file() {
  if [ "$TARGET" = simulator ]; then
    cat "$(container)/$1" 2>/dev/null || true
  else
    copied=0
    pull "$1" "$TMP_LIB/cat" || copied=$?
    [ "$copied" != 1 ] || return 0
    [ "$copied" = 0 ] && cat "$TMP_LIB/cat"
  fi
}

# files_json REL: devicectl's listing of a folder on the device, in $TMP_LIB/files.json
# (result.files[]: name, metadata.size). Fails with 1 if there is no such folder, with 2 if the
# device did not answer: devicectl fails the same way for both, so the parent's listing tells.
files_json() {
  for attempt in 1 2 3; do
    dc_files info files --subdirectory "$1" --no-recurse --json-output "$TMP_LIB/files.json" >/dev/null 2>&1 && return 0
    case "$1" in */*) there "$1" || return $? ;; esac
    sleep 1
  done
  return 2
}

# there REL: whether the device has this file or folder: 1 if not, 2 if it did not answer.
there() {
  files_json "$(dirname "$1")" || return $?
  python3 -I -c '
import json, sys
files = json.load(open(sys.argv[1])).get("result", {}).get("files", [])
sys.exit(0 if any(f.get("name") == sys.argv[2] for f in files) else 1)' "$TMP_LIB/files.json" "$(basename "$1")"
}

# list REL: the names in a folder, one per line (nothing if it isn't there). Fails if the device
# did not answer: an answer that didn't come is never an empty folder.
list() {
  if [ "$TARGET" = simulator ]; then
    ls -1 "$(container)/$1" 2>/dev/null || true
  else
    listed=0
    files_json "$1" || listed=$?
    [ "$listed" != 1 ] || return 0
    [ "$listed" = 0 ] || return 2
    python3 -I -c '
import json, sys
for f in json.load(open(sys.argv[1])).get("result", {}).get("files", []):
    if f.get("name"): print(f["name"])' "$TMP_LIB/files.json"
  fi
}

# must COMMAND...: its output; ends the script if the device did not answer. As X="$(must …)".
must() { "$@" || fail "the device did not answer ($*): is it unlocked and within reach?"; }

# size REL: a file's size in bytes (0 if it isn't there). Fails if the device did not answer.
size() {
  if [ "$TARGET" = simulator ]; then
    f="$(container)/$1"
    if [ -f "$f" ]; then wc -c < "$f" | tr -d ' '; else echo 0; fi
  else
    listed=0
    files_json "$(dirname "$1")" || listed=$?
    [ "$listed" != 1 ] || { echo 0; return 0; }
    [ "$listed" = 0 ] || return 2
    python3 -I -c '
import json, sys
sizes = {f.get("name"): f.get("metadata", {}).get("size", 0) for f in json.load(open(sys.argv[1])).get("result", {}).get("files", [])}
print(sizes.get(sys.argv[2], 0))' "$TMP_LIB/files.json" "$(basename "$1")"
  fi
}

# empty_dir REL: empties a folder in the container (made if it isn't there). On a device only the
# app itself can: it is launched with the folder as its library and `-EmptyLibrary YES`, which it
# obeys only for a folder in its Documents (MeasuringRun.swift, MeasureLibrary).
empty_dir() {
  if [ "$TARGET" = simulator ]; then
    c="$(container)"
    rm -rf "${c:?}/$1" && mkdir -p "$c/$1"
  else
    case "$1" in Documents/?*) ;; *) fail "only a folder in the app's Documents is emptied, not $1" ;; esac
    # Gone once the app has emptied the folder.
    echo "eval/ios/lib.sh, empty_dir" > "$TMP_LIB/to-be-emptied"
    push "$TMP_LIB/to-be-emptied" "$1/to-be-emptied"
    launch -LibraryFolder "${1#Documents/}" -EmptyLibrary YES
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      names="$(must list "$1")" || exit 1
      if ! printf '%s\n' "$names" | grep -qx to-be-emptied; then
        quit_app
        return 0
      fi
      sleep 2
    done
    fail "the app did not empty $1: is it a Debug build of now (make ios-device)?"
  fi
}

# copy_in REL_FROM REL_TO: a folder copied within the container (REL_TO is replaced).
copy_in() {
  if [ "$TARGET" = simulator ]; then
    c="$(container)"
    rm -rf "${c:?}/$2" && cp -R "$c/$1" "$c/$2"
  else
    pull "$1" "$TMP_LIB/copy" || fail "no $1 on the device"
    push "$TMP_LIB/copy" "$2"
    rm -rf "$TMP_LIB/copy"
  fi
}

# app_processes: the process IDs of the app on the device, one per line. Fails if it did not answer.
app_processes() {
  processes || return 2
  python3 -I -c '
import json, sys, urllib.parse
for p in json.load(open(sys.argv[1]))["result"]["runningProcesses"]:
    if urllib.parse.unquote(p.get("executable") or "").endswith("/Note Taker.app/Note Taker"): print(p["processIdentifier"])' "$TMP_LIB/ps.json"
}

# processes: the device's processes in $TMP_LIB/ps.json. Fails if it did not answer.
processes() {
  for attempt in 1 2 3; do
    xcrun devicectl device info processes --device "$DEV" --json-output "$TMP_LIB/ps.json" -q >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 2
}

# check_idle: before the app on a device is ended by a launch or an install: stops when the
# person's app runs with a recording or an import going on in its own library, or when that can't
# be seen. FORCE=1 goes on anyway. A run of this script's own (PID) doesn't count.
check_idle() {
  [ "${FORCE:-0}" = 1 ] && return 0
  running="$(app_processes)" || fail "can't see whether the app is busy on the device (unlock it, or go on anyway with FORCE=1 or --force)"
  running="$(printf '%s\n' "$running" | grep -vx "${PID:-none}" || true)"
  [ -n "$running" ] || return 0
  ids="$(recording_ids "$APP_SUPPORT")" || fail "the app runs, and its library can't be read (close it, or go on anyway with FORCE=1 or --force)"
  for id in $ids; do
    recording="$(cat_file "$APP_SUPPORT/Recordings/$id/recording.json")" ||
      fail "the app runs, and its library can't be read (close it, or go on anyway with FORCE=1 or --force)"
    case "$(printf '%s' "$recording" | state_of)" in
      recording | importing)
        fail "the app is open on the device, with a recording being made, transcribed or interrupted ($id).
  Ending the app now would cut it off. Wait until it is ready, or close the app yourself; or go on
  anyway with FORCE=1 or --force." ;;
    esac
  done
}

# launch ARG...: (re)starts the app with launch arguments; sets PID.
launch() {
  if [ "$TARGET" = simulator ]; then
    out="$(xcrun simctl launch --terminate-running-process "$DEV" "$BUNDLE" "$@")" || fail "simctl launch failed"
    PID="${out##* }"
  else
    check_idle
    xcrun devicectl device process launch --device "$DEV" --terminate-existing -q \
      --json-output "$TMP_LIB/launch.json" "$BUNDLE" -- "$@" >/dev/null || fail "devicectl could not launch the app"
    PID="$(python3 -I -c '
import json, sys
def find(v):
    if isinstance(v, dict):
        if "processIdentifier" in v: return v["processIdentifier"]
        for x in v.values():
            r = find(x)
            if r is not None: return r
    if isinstance(v, list):
        for x in v:
            r = find(x)
            if r is not None: return r
print(find(json.load(open(sys.argv[1]))) or "")' "$TMP_LIB/launch.json")"
  fi
  [ -n "$PID" ] || fail "no process id for the launched app"
}

# kill9 PID: SIGKILL, as a crash.
kill9() {
  if [ "$TARGET" = simulator ]; then
    kill -9 "$1" 2>/dev/null
  else
    xcrun devicectl device process signal --device "$DEV" --pid "$1" --signal SIGKILL -q >/dev/null 2>&1
  fi
}

# alive PID: whether the app's process still runs: 1 if not, 2 if the device did not answer.
alive() {
  if [ "$TARGET" = simulator ]; then
    kill -0 "$1" 2>/dev/null
  else
    processes || return 2
    python3 -I -c '
import json, sys
processes = json.load(open(sys.argv[1]))["result"]["runningProcesses"]
sys.exit(0 if any(p.get("processIdentifier") == int(sys.argv[2]) for p in processes) else 1)' "$TMP_LIB/ps.json" "$1"
  fi
}

# ended PID: whether the app's process is gone: not in two answers in a row. An answer that
# doesn't come says nothing.
ended() {
  for attempt in 1 2; do
    answer=0
    alive "$1" || answer=$?
    [ "$answer" = 1 ] || return 1
    [ "$TARGET" = simulator ] || sleep 1
  done
}

# quit_app: ends the app this script launched (PID), if it still runs.
quit_app() {
  [ -n "${PID:-}" ] || return 0
  if [ "$TARGET" = simulator ]; then
    xcrun simctl terminate "$DEV" "$BUNDLE" >/dev/null 2>&1 || true
  else
    # SIGTERM, then SIGKILL when that didn't do it.
    for signal in SIGTERM SIGTERM SIGKILL SIGKILL; do
      xcrun devicectl device process signal --device "$DEV" --pid "$PID" --signal "$signal" -q >/dev/null 2>&1 || true
      sleep 1
      if ended "$PID"; then PID=""; return 0; fi
    done
    printf '\n%s: the app may still run on the device, with the measuring arguments. CLOSE IT THERE before using it: it would record the test file, not the microphone.\n' "$SCRIPT" >&2
  fi
  PID=""
}

# models_present: whether the app has its speech models (they stay at the app's support folder,
# whatever -LibraryFolder says).
models_present() {
  names="$(must list "$APP_SUPPORT/Models")" || exit 1
  for m in parakeet-tdt-0.6b-v3 silero-vad speaker-diarization; do
    printf '%s\n' "$names" | grep -qx "$m" || return 1
  done
}

# copy_models: this Mac's downloaded models into the app, so it needs no download.
copy_models() {
  [ -d "$MAC_MODELS/parakeet-tdt-0.6b-v3" ] ||
    fail "no models on this Mac at $MAC_MODELS (open the Mac app once, or run apple-eval)"
  for m in parakeet-tdt-0.6b-v3 silero-vad speaker-diarization; do
    push "$MAC_MODELS/$m" "$APP_SUPPORT/Models/$m"
  done
}

# prepare_audio NAME: the audio and its reference on this Mac; sets AUDIO and REFERENCE (may be
# empty). fleurs-hour: the FLEURS-nl test set joined as `apple-eval concat` joins it, made once
# in build/ios-measure/. conversation-60m, conversation-10m: eval/data/mls-nl/. Else a file, with
# FILE.json beside it as its reference if there is one.
prepare_audio() {
  [ -z "${REFERENCE_ARG:-}" ] || [ -f "$REFERENCE_ARG" ] || fail "no reference file $REFERENCE_ARG"
  case "$1" in
    fleurs-hour)
      AUDIO="$ROOT/build/ios-measure/fleurs-hour.wav"
      REFERENCE="$ROOT/build/ios-measure/fleurs-hour.json"
      if [ ! -f "$AUDIO" ] || [ ! -f "$REFERENCE" ]; then
        [ -f "$ROOT/eval/data/fleurs-nl/test.tsv" ] && [ -d "$ROOT/eval/data/fleurs-nl/test" ] ||
          fail "no FLEURS-nl test set in eval/data/fleurs-nl: fetch it with eval/fetch-fleurs.sh"
        E="$ROOT/apps/apple/Tools/apple-eval/.build/release/apple-eval"
        if [ ! -x "$E" ] || [ "$ROOT/apps/apple/Tools/apple-eval/Sources/apple-eval/main.swift" -nt "$E" ]; then
          step "apple-eval (release), for joining the FLEURS hour"
          swift build -c release --package-path "$ROOT/apps/apple/Tools/apple-eval" >/dev/null || fail "apple-eval did not build"
        fi
        mkdir -p "$ROOT/build/ios-measure"
        "$E" join --tsv "$ROOT/eval/data/fleurs-nl/test.tsv" --audio-dir "$ROOT/eval/data/fleurs-nl/test" \
          --out "$AUDIO.part.wav" --ref "$REFERENCE.part" || fail "apple-eval join failed"
        mv "$AUDIO.part.wav" "$AUDIO" && mv "$REFERENCE.part" "$REFERENCE"
      fi
      ;;
    conversation-60m | conversation-10m)
      AUDIO="$ROOT/eval/data/mls-nl/$1.wav"
      REFERENCE="$ROOT/eval/data/mls-nl/$1.json"
      [ -f "$AUDIO" ] || fail "no $AUDIO: make it with eval/make_conversation.py (eval/README.md)"
      ;;
    *)
      AUDIO="$1"
      REFERENCE="${REFERENCE_ARG:-${1%.*}.json}"
      [ -f "$AUDIO" ] || fail "no audio file $AUDIO"
      ;;
  esac
  [ -n "${REFERENCE_ARG:-}" ] && REFERENCE="$REFERENCE_ARG"
  [ -f "$REFERENCE" ] || REFERENCE=""
}

# push_audio: AUDIO (and REFERENCE) into Documents/measure-input/; sets AUDIO_ARG and REF_ARG,
# the app's paths (relative to its Documents).
push_audio() {
  AUDIO_ARG="measure-input/$(basename "$AUDIO")"
  push "$AUDIO" "Documents/$AUDIO_ARG"
  REF_ARG=""
  if [ -n "$REFERENCE" ]; then
    REF_ARG="measure-input/$(basename "${AUDIO%.*}").reference.json"
    push "$REFERENCE" "Documents/$REF_ARG"
  fi
}

# new_report RUN BEFORE: the newest report Documents/measure/RUN-*.json not in BEFORE (names);
# nothing if there is none, or the device did not answer.
new_report() {
  names="$(list Documents/measure)" || return 0
  printf '%s\n' "$names" | grep "^$1-.*\.json$" | grep -vxF "$2" | tail -1 || true
}

# wait_report RUN BEFORE TIMEOUT: waits for a new report while the app (PID) runs; sets REPORT_NAME.
wait_report() {
  deadline=$(( $(date +%s) + $3 ))
  while :; do
    REPORT_NAME="$(new_report "$1" "$2")"
    [ -n "$REPORT_NAME" ] && return 0
    if ended "$PID"; then
      REPORT_NAME="$(new_report "$1" "$2")"
      [ -n "$REPORT_NAME" ] && return 0
      fail "the app ended without a report (a crash? see ~/Library/Logs/DiagnosticReports, or the device's crash logs)"
    fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "no report after $3 s (the app is ended now)"
    sleep "$POLL"
  done
}

# check_report FILE RUN AUDIO LAUNCHED UNITS: whether a report is of the run asked for: the same
# kind, audio file name and encoder units (ane, gpu), and not from before the launch (seconds since
# 1970; the device's clock may differ by two minutes).
check_report() {
  python3 -I -c '
import datetime, json, sys
path, run, audio, launched, units = sys.argv[1:]
r = json.load(open(path))
encoder = {"ane": "cpuAndNeuralEngine", "gpu": "cpuAndGPU"}[units]
wrong = [f"{what} is {got}, not {want}" for what, got, want in [
    ("the run", r.get("run"), run), ("the audio", r.get("audio_file", audio), audio),
    ("the encoder", r.get("compute_units", {}).get("asr_encoder"), encoder)] if got != want]
started = datetime.datetime.fromisoformat(r["started_at"].replace("Z", "+00:00")).timestamp()
if started < float(launched) - 120: wrong.append("it is from " + r["started_at"] + ", before this run")
if wrong: sys.exit("not the report of this run: " + "; ".join(wrong))' "$@"
}

# recording_ids REL_LIBRARY: the recordings in a library (container-relative), one id per line.
# Fails if the device did not answer.
recording_ids() {
  names="$(list "$1/Recordings")" || return 2
  printf '%s\n' "$names" | grep -E '^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$' || true
}

# state_of: the state in a recording.json on standard input ("" if it can't be read).
state_of() {
  python3 -I -c '
import json, sys
try: print(json.load(sys.stdin)["state"])
except Exception: print("")'
}

# recording_state REL_LIBRARY ID: its state ("" if it can't be read, or the device did not answer).
recording_state() { cat_file "$1/Recordings/$2/recording.json" | state_of; }
