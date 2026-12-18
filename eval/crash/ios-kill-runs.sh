#!/bin/sh
# Kill runs on iOS (docs/release/crash-safety.md, "iOS"): the Mac's eval/crash/kill-runs.sh and
# phase-kills.sh with the app itself. A conversation (--audio) is recorded through the fake
# microphone (`-MeasureRun live`) at up to --speed × real time, so transcription falls behind; the app
# is killed (SIGKILL) after --kill-at seconds of audio, then relaunched with -FinishInterrupted
# YES (it finishes the interrupted recording as "Afronden" does) and killed again 1.5, 3 and 5 s
# into finishing, during the speaker pass and (simulator) right after transcript.json is saved,
# then finished. A copy of the first interrupted state is finished without further kills (the
# reference: identical text expected), and the same audio recorded without a kill gives the
# segments before the kill (identical expected). On the simulator also the full-disk run: the
# FLEURS hour at 100× into a library on a 200 MB disk image with 40 MB taken (eval/crash/full-runs.sh).
#
#   eval/crash/ios-kill-runs.sh [--simulator] [--audio NAME] [--speed X] [--kill-at S] [--no-full-disk] [--force]
#
# Libraries go in the app's Documents/crash/ (emptied first); this Mac's copies and logs in
# $OUT/<target>-<time>/ (default build/crash-runs-ios/), so no run touches another's results. The
# app must be a Debug build with its models (eval/ios/measure.sh --copy-models). --audio and
# --kill-at: conversation-10m and 480 on a simulator; conversation-60m and 3000 on a device, which
# finishes ten minutes before the later kills can land. --speed: 100 on a simulator, 20 on a device,
# where each look at the recording is a devicectl call or two and the kill comes as much later. The
# seconds recorded at the kill are read from the audio on disk. Exits 1 when a text differs, and
# also when a kill didn't land where it was meant to: then nothing was tested. --force: see
# eval/ios/measure.sh.
set -eu
. "$(dirname "$0")/../ios/lib.sh"

TARGET=device SPEED="" KILL_AT="" AUDIO_NAME="" FULL_DISK=1
while [ $# -gt 0 ]; do
  case "$1" in
    --simulator) TARGET=simulator ;;
    --device) TARGET=device ;;
    --speed) SPEED=$2; shift ;;
    --kill-at) KILL_AT=$2; shift ;;
    --audio) AUDIO_NAME=$2; shift ;;
    --no-full-disk) FULL_DISK=0 ;;
    --force) export FORCE=1 ;;
    *) sed -n '13p' "$0" | sed 's/^# //' >&2; exit 2 ;;
  esac
  shift
done
OUT="${OUT:-$ROOT/build/crash-runs-ios}"
if [ "$TARGET" = simulator ]; then
  SPEED="${SPEED:-100}" AUDIO_NAME="${AUDIO_NAME:-conversation-10m}" KILL_AT="${KILL_AT:-480}"
else
  SPEED="${SPEED:-20}" AUDIO_NAME="${AUDIO_NAME:-conversation-60m}" KILL_AT="${KILL_AT:-3000}"
fi

target_init "$TARGET"
models_present || fail "the app has no speech models (eval/ios/measure.sh --copy-models)"
S="$OUT/$TARGET-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$S"
echo "$TARGET $DEV; output in $S"
prepare_audio "$AUDIO_NAME"
push_audio
AUDIO_S="$(afinfo "$AUDIO" | awk '/estimated duration/ { print $3 }')"
[ -n "$AUDIO_S" ] || fail "the length of $AUDIO is not known"
STATUS=0

# measurements.jsonl of the only recording in a library: lines with this event (and phase).
# Fails if the device did not answer.
count() { # LIB EVENT [PHASE]
  id="$(recording_ids "$1")" || return 2
  id="$(printf '%s\n' "$id" | head -1)"
  [ -n "$id" ] || { echo 0; return; }
  lines="$(cat_file "$1/Recordings/$id/measurements.jsonl")" || return 2
  printf '%s\n' "$lines" | python3 -I -c '
import json, sys
n = 0
for line in sys.stdin:
    try: s = json.loads(line)
    except Exception: continue
    if s.get("event") == sys.argv[1] and (len(sys.argv) < 3 or s.get("phase") == sys.argv[2]): n += 1
print(n)' "$2" ${3:+"$3"}
}

# wait_until TIMEOUT COMMAND...: polls until COMMAND succeeds, while the app runs.
wait_until() {
  limit=$1; shift
  deadline=$(( $(date +%s) + limit ))
  until "$@"; do
    if ended "$PID"; then return 2; fi
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep "${FAST:-$POLL}"
  done
}

more_than() {
  lines_now="$(count "$1" "$2" ${4:+"$4"})" || return 1
  [ "$lines_now" -gt "$3" ]
}
is_ready() { [ "$(recording_state "$1" "$(recording_ids "$1" | head -1)")" = ready ]; }

# finish LIB: launches the app to finish the library's interrupted recording; waits until ready.
finish() {
  launch -Measure YES -FinishInterrupted YES -LibraryFolder "${1#Documents/}"
  wait_until 3600 is_ready "$1" || fail "$1 was not finished (app ended or an hour passed)"
  quit_app
}

state_line() { # LIB: state, journal and files of its recording
  id="$(recording_ids "$1" | head -1)"
  # The journal: its lines, and whether the last checkpoint has the detector's state with it (a
  # resume from one without starts the speech detector afresh, crash-safety.md finding 11).
  journal="$(cat_file "$1/Recordings/$id/journal.jsonl" | python3 -I -c '
import json, sys
lines, last, detector = 0, None, None
for line in sys.stdin:
    try: d = json.loads(line)
    except Exception: continue
    lines += 1
    if d.get("type") == "detector": detector = d.get("at")
    if d.get("type") == "checkpoint":
        last = d["checkpoint"]["resume_sample"]
        kept = detector == last
        detector = None
if last is None: print(f"{lines} journal lines")
else: print(f"{lines} journal lines, last checkpoint at {last / 16000:.2f} s",
            "with" if kept else "WITHOUT", "the detector state")')"
  printf 'state %s, %s, files: %s' "$(recording_state "$1" "$id")" "$journal" \
    "$(list "$1/Recordings/$id" | tr '\n' ' ')"
  [ "$TARGET" = simulator ] && printf '(hidden: %s)' "$(cd "$(container)/$1/Recordings/$id" && ls -A | grep '^\.' | tr '\n' ' ')"
  echo
}

pull_transcript() { # LIB DEST
  id="$(recording_ids "$1" | head -1)"
  pull "$1/Recordings/$id/transcript.json" "$2" || fail "no transcript in $1"
}

step "1. The same audio without a kill, at ${SPEED}× (the reference for what came before the kill)"
empty_dir Documents/crash/whole
BEFORE="$(must list Documents/measure)" || exit 1
LAUNCHED=$(date +%s)
launch -Measure YES -MeasureRun live -MeasureAudio "$AUDIO_ARG" -MeasureSpeed "$SPEED" -LibraryFolder crash/whole
wait_report live "$BEFORE" 3600
pull "Documents/measure/$REPORT_NAME" "$S/whole.json" || fail "could not copy the report"
check_report "$S/whole.json" live "$(basename "$AUDIO_ARG")" "$LAUNCHED" ane || fail "Documents/measure/$REPORT_NAME (above)"
pull_transcript Documents/crash/whole "$S/whole-transcript.json"
quit_app
python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print("uninterrupted:", r.get("state"), r.get("words"), "words,", r.get("segments"), "segments", r.get("error", ""))' "$S/whole.json"

step "2. Recording, killed after $KILL_AT s of audio"
empty_dir Documents/crash/a
launch -Measure YES -MeasureRun live -MeasureAudio "$AUDIO_ARG" -MeasureSpeed "$SPEED" -LibraryFolder crash/a
FAST=0.1 wait_until 300 more_than Documents/crash/a start 0 || fail "the recording did not start"
ID="$(must recording_ids Documents/crash/a | head -1)"
[ -n "$ID" ] || fail "no recording in Documents/crash/a"
AUDIO_FILE="Documents/crash/a/Recordings/$ID/audio-16k.f32"
# By the audio on disk, not by the clock: the app may not reach --speed.
bytes=$(python3 -c "print(int($KILL_AT * 16000 * 4))")
recorded() {
  so_far="$(size "$AUDIO_FILE")" || return 1
  [ "$so_far" -ge "$bytes" ]
}
[ "$TARGET" = simulator ] && look=0.05 || look=0
FAST=$look wait_until 3600 recorded || fail "the recording ended before $KILL_AT s"
kill9 "$PID" || fail "the kill did not get through"
echo "killed (SIGKILL)"
sleep 1
KILLED_AT="$(must size "$AUDIO_FILE")" || exit 1
KILLED_AT="$(python3 -c "print(round($KILLED_AT / 64000, 1))")"
echo "left: $(state_line Documents/crash/a)"
echo "audio on disk: $KILLED_AT s of $AUDIO_S s"
# Killed while recording, or this tests something else.
[ "$(recording_state Documents/crash/a "$ID")" = recording ] || fail "the recording was not being made any more at the kill: use a lower --speed or --kill-at"
stops="$(must count Documents/crash/a stop)" || exit 1
if [ "$stops" != 0 ] || python3 -c "import sys; sys.exit(0 if $KILLED_AT >= $AUDIO_S - 0.5 else 1)"; then
  fail "the kill came after the whole file was recorded: use a lower --speed or --kill-at"
fi
# Copied there by way of this Mac on a device, where a copy is added to what is there.
[ "$TARGET" = simulator ] || empty_dir Documents/crash/clean
copy_in Documents/crash/a Documents/crash/clean

step "3. The reference: a copy of that state, finished without another kill"
started=$(now)
finish Documents/crash/clean
echo "finished in $(python3 -c "print(round($(now) - $started, 1))") s (launch included): $(state_line Documents/crash/clean)"
pull_transcript Documents/crash/clean "$S/clean-transcript.json"

step "4. Killed while finishing"
# kill_when WHEN DELAY TIMEOUT COMMAND...: finishes the interrupted recording and kills the app
# DELAY s after COMMAND succeeds. It landed if the recording is not finished; else the run fails.
kill_when() {
  when=$1 delay=$2 limit=$3; shift 3
  what="NOT KILLED: it was finished already"
  if ! is_ready Documents/crash/a; then
    launch -Measure YES -FinishInterrupted YES -LibraryFolder crash/a
    if wait_until "$limit" "$@"; then
      sleep "$delay"
      if kill9 "$PID"; then what=killed; else what="NOT KILLED: the kill did not get through"; fi
    else
      what="NOT KILLED: it never got there"
    fi
    sleep 1
    # Before the next launch, also when the kill didn't land.
    quit_app
    if [ "$what" = killed ] && [ "$(recording_state Documents/crash/a "$ID")" != recording ]; then
      what="killed TOO LATE: it was finished already"
    fi
  fi
  [ "$what" = killed ] || MISSED="$MISSED $when;"
  echo "$when: $what, $(state_line Documents/crash/a)"
}
MISSED=""
for t in 1.5 3 5; do
  n="$(must count Documents/crash/a start finishing)" || exit 1
  FAST=0.1 kill_when "$t s into finishing" "$t" 600 more_than Documents/crash/a start "$n" finishing
done
n="$(must count Documents/crash/a speakers)" || exit 1
FAST=0.1 kill_when "during the speaker pass" 0 1200 more_than Documents/crash/a speakers "$n"
if [ "$TARGET" = simulator ]; then
  saved() { [ -f "$(container)/Documents/crash/a/Recordings/$ID/transcript.json" ]; }
  FAST=0.02 kill_when "right after transcript.json was saved" 0 1200 saved
fi

step "5. Finished"
if is_ready Documents/crash/a; then
  echo "already ready"
else
  finish Documents/crash/a
fi
echo "$(state_line Documents/crash/a)"
pull_transcript Documents/crash/a "$S/a-transcript.json"
cat_file "Documents/crash/a/Recordings/$ID/measurements.jsonl" > "$S/a-measurements.jsonl"

step "6. Compared"
python3 -I - "$S" "$KILLED_AT" > "$S/compare.txt" <<'PY' || STATUS=1
import json, sys
S, killed = sys.argv[1], float(sys.argv[2])
def load(name): return json.load(open(f"{S}/{name}-transcript.json"))
def words(t): return [w["text"] for s in t["segments"] for se in s["sentences"] for w in se["words"]]
def segs(t, before):
    return [(round(s["start"], 2), " ".join(w["text"] for se in s["sentences"] for w in se["words"]))
            for s in t["segments"] if s["end"] < before]
clean, a, whole = load("clean"), load("a"), load("whole")
print(f"killed run vs. its copy finished without kills: same text {words(clean) == words(a)}"
      f" | words {len(words(clean))} {len(words(a))} | segments {len(clean['segments'])} {len(a['segments'])}")
before = killed - 10
w = segs(whole, before)
for name, t in [("clean", clean), ("killed", a)]:
    x = segs(t, before)
    diff = [(p, q) for p, q in zip(x, w) if p != q][:3]
    same = "identical" if x == w else f"differ ({len(x)} vs {len(w)} segments): {diff}"
    print(f"{name} vs. uninterrupted, the {len(w)} segments before {before:.0f} s: {same}")
sys.exit(0 if words(clean) == words(a) and segs(clean, before) == w and segs(a, before) == w else 1)
PY
cat "$S/compare.txt"
[ "$STATUS" = 0 ] && echo "identical, as expected" || echo "NOT identical: see above"
if [ -n "$MISSED" ]; then
  STATUS=1
  echo "NOT TESTED, the kill did not land:$MISSED"
fi

if [ "$TARGET" = simulator ] && [ "$FULL_DISK" = 1 ]; then
  step "7. Full disk (simulator): the FLEURS hour at 100× into a 200 MB disk image, 40 MB taken"
  F="$S/full"
  mkdir -p "$F"
  prepare_audio fleurs-hour
  push_audio
  hdiutil create -size 200m -fs APFS -volname nt-ios-full -ov "$F/full.dmg" -quiet
  hdiutil attach "$F/full.dmg" -mountpoint "$F/vol" -nobrowse -quiet
  detach() { hdiutil detach "$F/vol" -quiet 2>/dev/null || hdiutil detach "$F/vol" -force -quiet 2>/dev/null || true; }
  # The app first: it has the library on the image open.
  trap 'quit_app; detach; cleanup' EXIT
  mkfile 40m "$F/vol/filler"
  free_mb() { df -m "$F/vol" | awk 'NR==2 {print $4}'; }
  echo "free at the start: $(free_mb) MB"
  BEFORE="$(must list Documents/measure)" || exit 1
  launch -Measure YES -MeasureRun live -MeasureAudio "$AUDIO_ARG" -MeasureSpeed 100 -LibraryFolder "$F/vol/store"
  wait_report live "$BEFORE" 3600
  pull "Documents/measure/$REPORT_NAME" "$F/report.json" || fail "could not copy the report"
  quit_app
  echo "free at the end: $(free_mb) MB"
  python3 -I - "$F" <<'PY' | tee "$F/summary.txt"
import glob, json, os, sys
F = sys.argv[1]
r = json.load(open(f"{F}/report.json"))
print("report:", "error " + r["error"] if r.get("error") else "no error", "| stopped by the app:", r.get("stopped_by_app", False),
      "|", r.get("recording_error", ""))
rec = glob.glob(f"{F}/vol/store/Recordings/*/")[0]
m = json.load(open(rec + "recording.json"))
size = os.path.getsize(rec + "audio-16k.f32")
print(f"recording: state {m['state']}, {m.get('duration', 0) / 60:.2f} min ({m.get('duration', 0):.1f} s),"
      f" {m.get('wordCount')} words; audio-16k.f32 {size} bytes, whole samples {size % 4 == 0}")
print("files:", " ".join(sorted(os.listdir(rec))))
print("events:", {k: round(v, 1) for k, v in sorted(r.get("events", {}).items(), key=lambda x: x[1])})
PY
  detach
fi
exit "$STATUS"
