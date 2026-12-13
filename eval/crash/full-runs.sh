#!/bin/sh
# Full-disk runs on small APFS disk images (docs/release/crash-safety.md).
set -u
cd "$(dirname "$0")/../.."
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
mkdir -p "${OUT:-build/crash-runs}"
S="$(cd "${OUT:-build/crash-runs}" && pwd)/full"
ARGS="--tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test"
rm -rf $S && mkdir -p $S
free_mb() { df -m "$1" | awk 'NR==2 {print $4}'; }
for run in check nocheck; do
  hdiutil create -size 200m -fs APFS -volname "nt-$run" -ov "$S/$run.dmg" -quiet
  hdiutil attach "$S/$run.dmg" -mountpoint "$S/vol-$run" -nobrowse -quiet
  V="$S/vol-$run"
  mkfile 40m "$V/filler"
  echo "$run: $(free_mb $V) MB free at the start"
  extra=""; [ $run = nocheck ] && extra="--no-space-check"
  $E live $ARGS --speed 100 --store "$V/store" --report-every 300 $extra --out "$S/$run.json" > "$S/$run.log" 2>&1
  echo "$run: exit $?, $(free_mb $V) MB free; $(grep -E 'disk full|recorded .* min|rror' $S/$run.log | tail -3 | tr '\n' ' ')"
  rec=$(ls -d "$V"/store/Recordings/*/)
  python3 -c "import json; r=json.load(open('${rec}recording.json')); print('  state', r['state'], 'duration', round(r['duration'],1))"
  size=$(wc -c < "${rec}audio-16k.f32" | tr -d " "); echo "  audio-16k.f32: $size bytes, whole samples: $([ $((size % 4)) = 0 ] && echo yes || echo no); files: $(ls $rec | tr '\n' ' ')"
  if [ $run = nocheck ]; then
    rm "$V/filler"
    $E resume $ARGS --store "$V/store" --finish --out "$S/$run-finish.json" > "$S/$run-finish.log" 2>&1
    echo "  after freeing 40 MB, finish: exit $?; $(tail -1 $S/$run-finish.log)"
    python3 -c "import json; r=json.load(open('${rec}recording.json')); print('  state', r['state'], 'duration', round(r['duration'],1))"
  fi
  hdiutil detach "$V" -quiet
done
