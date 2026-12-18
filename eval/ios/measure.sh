#!/bin/sh
# A measuring run of the iOS app (ADR 0011 "Evidence", docs/release/base-iphone.md): the app's own
# import or recording of a file, unattended, on the connected iPhone (the default) or a simulator.
#
#   eval/ios/measure.sh [--simulator] import|live [--audio fleurs-hour|conversation-60m|conversation-10m|FILE]
#       [--reference REF.json] [--units ane|gpu] [--mode default|measurement] [--speed X]
#       [--copy-models] [--install] [--force] [--library NAME] [--timeout S] [--results DIR]
#
# It prepares the audio (fleurs-hour: the FLEURS-nl test set joined as `apple-eval concat` joins
# it, with its reference, made once in build/ios-measure/), copies it into the app's Documents,
# launches the Debug app with the measuring arguments (`-Measure YES -MeasureRun …`, see
# MeasuringRun.swift), waits for Documents/measure/<run>-<time>.json, copies it to --results
# (eval/results/ios/ for a device; build/ios-measure/results/ for the simulator, whose numbers
# are this Mac's, not a phone's) and prints × real time, memory and the WER (eval/wer.py).
#
# The app must be a Debug build (measuring is Debug only; --install builds and installs one) with
# its models: --copy-models copies this Mac's downloaded models into it, so it needs no download.
# The recordings go into a library of their own (--library, in the app's Documents), never the
# person's: measure-library, emptied first (lib.sh, empty_dir). The app is ended afterwards, also
# when the run fails: left open it would go on recording the test file (lib.sh, cleanup). On a
# device it stops when the app is busy with the person's own recording; --force goes on anyway.
set -eu
. "$(dirname "$0")/lib.sh"

usage() { sed -n '4,7p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
TARGET=device RUN="" AUDIO_NAME=conversation-60m UNITS=ane MODE=default SPEED=1 COPY_MODELS=0 INSTALL=0
LIBRARY=measure-library TIMEOUT="" RESULTS="" REFERENCE_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --simulator) TARGET=simulator ;;
    --device) TARGET=device ;;
    import | live) RUN=$1 ;;
    --audio) AUDIO_NAME=$2; shift ;;
    --reference) REFERENCE_ARG=$2; shift ;;
    --units) UNITS=$2; shift ;;
    --mode) MODE=$2; shift ;;
    --speed) SPEED=$2; shift ;;
    --copy-models) COPY_MODELS=1 ;;
    --install) INSTALL=1 ;;
    --force) export FORCE=1 ;;
    --library) LIBRARY=$2; shift ;;
    --timeout) TIMEOUT=$2; shift ;;
    --results) RESULTS=$2; shift ;;
    -h | --help) usage ;;
    *) printf 'unknown argument: %s\n' "$1" >&2; usage ;;
  esac
  shift
done
[ -n "$RUN" ] || usage
case "$UNITS" in ane | gpu) ;; *) fail "--units ane or gpu, not $UNITS" ;; esac
case "$MODE" in default | measurement) ;; *) fail "--mode default or measurement, not $MODE" ;; esac
case "$LIBRARY" in "" | /* | *..*) fail "--library is a folder name in the app's Documents" ;; esac
[ "$RUN" = import ] && [ "$SPEED" != 1 ] && fail "--speed is for live runs"

step "Audio: $AUDIO_NAME"
prepare_audio "$AUDIO_NAME"
echo "$AUDIO${REFERENCE:+ (reference $REFERENCE)}"

step "Target"
[ "$INSTALL" = 0 ] || install_app
target_init "$TARGET"
echo "$TARGET $DEV"
[ -n "$RESULTS" ] || { [ "$TARGET" = simulator ] && RESULTS="$ROOT/build/ios-measure/results" || RESULTS="$ROOT/eval/results/ios"; }
mkdir -p "$RESULTS"

if [ "$COPY_MODELS" = 1 ]; then
  step "Models from this Mac"
  copy_models
fi
models_present || fail "the app has no speech models: run with --copy-models, or open the app and download them"

step "Copying the audio into the app"
push_audio
echo "Documents/$AUDIO_ARG${REF_ARG:+, Documents/$REF_ARG}"
empty_dir "Documents/$LIBRARY"

# The audio's length, for the time allowed: an hour's import takes minutes, a live run its length.
AUDIO_S="$(afinfo "$AUDIO" 2>/dev/null | awk '/estimated duration/ { print int($3) + 1 }')"
[ -n "$AUDIO_S" ] || AUDIO_S=3600
if [ -z "$TIMEOUT" ]; then
  if [ "$RUN" = live ]; then
    TIMEOUT=$(python3 -c "print(int($AUDIO_S / $SPEED + 1800))")
  else
    TIMEOUT=$(( AUDIO_S + 1800 ))
  fi
fi

step "Running $RUN (time allowed: $TIMEOUT s)"
BEFORE="$(must list Documents/measure)" || exit 1
set -- -Measure YES -MeasureRun "$RUN" -MeasureAudio "$AUDIO_ARG" -LibraryFolder "$LIBRARY" \
  -MeasureComputeUnits "$UNITS" -AudioSessionMode "$MODE"
[ -n "$REF_ARG" ] && set -- "$@" -MeasureReference "$REF_ARG"
[ "$RUN" = live ] && set -- "$@" -MeasureSpeed "$SPEED"
echo "launch arguments: $*"
STARTED=$(date +%s)
launch "$@"
echo "the app runs (PID $PID)"
wait_report "$RUN" "$BEFORE" "$TIMEOUT"
echo "report after $(( $(date +%s) - STARTED )) s: $REPORT_NAME"

stem="$(basename "${AUDIO%.*}")"
suffix=""
[ "$RUN" = live ] && suffix="-x$SPEED"
OUT_FILE="$RESULTS/$TARGET-$stem-$RUN-$UNITS-$MODE$suffix-${REPORT_NAME#"$RUN"-}"
pull "Documents/measure/$REPORT_NAME" "$TMP_LIB/report.json" || fail "could not copy the report"
quit_app
check_report "$TMP_LIB/report.json" "$RUN" "$(basename "$AUDIO_ARG")" "$STARTED" "$UNITS" || fail "Documents/measure/$REPORT_NAME (above)"
mv "$TMP_LIB/report.json" "$OUT_FILE"
echo "copied to $OUT_FILE"

step "Summary"
python3 -I "$ROOT/eval/ios/summary.py" --report "$OUT_FILE"
if python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); sys.exit(0 if r.get("ref") and r.get("hyp") else 1)' "$OUT_FILE"; then
  python3 -I "$ROOT/eval/wer.py" "$OUT_FILE"
fi
python3 -I -c 'import json, sys; sys.exit(1 if json.load(open(sys.argv[1])).get("error") else 0)' "$OUT_FILE" ||
  fail "the run reported an error (above)"
