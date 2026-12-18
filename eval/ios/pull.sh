#!/bin/sh
# Copies a recording made on the iPhone (or a simulator) back to this Mac, for the soak runs a
# person makes by hand with `-Measure YES` (docs/release/base-iphone.md: an hour with the screen
# locked, a call), and summarizes its measurements.jsonl (eval/ios/summary.py).
#
#   eval/ios/pull.sh [--simulator] [--library NAME] [--out DIR] [--no-audio] [ID|latest|list]
#
# ID: the recording's folder name (a UUID); latest (the default): the one made last; list: the
# recordings, newest first. --library NAME: a library in the app's Documents (as -LibraryFolder
# NAME); without it the app's own library. Copies recording.json, transcript.json,
# measurements.jsonl and, unless --no-audio, audio-16k.f32 (230 MB an hour) to DIR/<ID>/
# (default build/ios-pull/). An earlier copy there is replaced file by file, once the new file has
# arrived; other files in it stay. Exits 1 if a file on the device could not be copied.
set -eu
. "$(dirname "$0")/lib.sh"

usage() { sed -n '6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
TARGET=device LIBRARY="$APP_SUPPORT" OUT="$ROOT/build/ios-pull" AUDIO=1 WHICH=latest
while [ $# -gt 0 ]; do
  case "$1" in
    --simulator) TARGET=simulator ;;
    --device) TARGET=device ;;
    --library) case "$2" in /* | *..*) fail "--library is a folder name in the app's Documents" ;; esac
      LIBRARY="Documents/$2"; shift ;;
    --out) OUT=$2; shift ;;
    --no-audio) AUDIO=0 ;;
    -h | --help) usage ;;
    -*) printf 'unknown argument: %s\n' "$1" >&2; usage ;;
    *) WHICH=$1 ;;
  esac
  shift
done

target_init "$TARGET"

# Every recording with its creation time and state, newest first: "id<TAB>created<TAB>state<TAB>title".
recordings() {
  ids="$(must recording_ids "$LIBRARY")" || exit 1
  # Read whole before sorting: of half a list, the wrong one could be the latest.
  rows="$(for id in $ids; do
    json="$(must cat_file "$LIBRARY/Recordings/$id/recording.json")" || exit 1
    printf '%s' "$json" | python3 -I -c '
import json, sys
try: r = json.load(sys.stdin)
except Exception: r = {}
print("\t".join([sys.argv[1], r.get("createdAt", "?"), r.get("state", "unreadable"), r.get("title", "")]))' "$id"
  done)" || exit 1
  printf '%s\n' "$rows" | sort -t "$(printf '\t')" -k2 -r
}

case "$WHICH" in
  list)
    all="$(recordings)" || exit 1
    printf '%s\n' "$all" | awk -F'\t' 'NF { printf "%s  %s  %-10s %s\n", $1, $2, $3, $4 }'
    exit
    ;;
  latest)
    all="$(recordings)" || exit 1
    ID="$(printf '%s\n' "$all" | head -1 | cut -f1)"
    [ -n "$ID" ] || fail "no recordings in $LIBRARY on the $TARGET"
    ;;
  *)
    ID="$WHICH"
    ids="$(must recording_ids "$LIBRARY")" || exit 1
    printf '%s\n' "$ids" | grep -qx "$ID" || fail "no recording $ID in $LIBRARY on the $TARGET (try: list)"
    ;;
esac

step "Recording $ID ($TARGET $DEV)"
DEST="$OUT/$ID"
mkdir -p "$DEST"
there="$(must list "$LIBRARY/Recordings/$ID")" || exit 1
FAILED="" COPIED=""
FILES="recording.json transcript.json measurements.jsonl"
[ "$AUDIO" = 1 ] && FILES="$FILES audio-16k.f32"
for f in $FILES; do
  if ! printf '%s\n' "$there" | grep -qx "$f"; then
    echo "$f: not there"
  # Beside the destination, so that it is moved there whole.
  elif pull "$LIBRARY/Recordings/$ID/$f" "$DEST/.$f.part"; then
    mv -f "$DEST/.$f.part" "$DEST/$f"
    COPIED="$COPIED $f"
    echo "$f: $(wc -c < "$DEST/$f" | tr -d ' ') bytes"
  else
    FAILED="$FAILED $f"
    echo "$f: NOT COPIED"
  fi
done
echo "in $DEST"
[ -z "$FAILED" ] || fail "could not copy:$FAILED (an earlier copy of it is still there); try again"

case " $COPIED " in *" measurements.jsonl "*) measured=1 ;; *) measured=0 ;; esac
if [ "$measured" = 1 ]; then
  step "Measurements (eval/ios/summary.py)"
  python3 -I "$ROOT/eval/ios/summary.py" "$DEST/measurements.jsonl" --json "$DEST/summary.json"
else
  echo "no measurements.jsonl: the app was not launched with -Measure YES for this recording"
fi
