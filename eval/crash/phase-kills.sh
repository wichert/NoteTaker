#!/bin/sh
set -u
cd "$(dirname "$0")/../.."
mkdir -p "${OUT:-build/crash-runs}"
S="$(cd "${OUT:-build/crash-runs}" && pwd)/kill"
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
ARGS="--tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --limit 100"
rm -rf $S/origin $S/p-*
$E live $ARGS --speed 200 --store $S/origin --kill-after 600 --out $S/k.json > $S/origin.log 2>&1
ls -d $S/origin/Recordings/*/ > /dev/null || { echo "no origin"; exit 1; }
# The reference: the same interrupted recording, finished without another kill.
cp -R $S/origin $S/p-reference
$E resume $ARGS --store $S/p-reference --finish --out $S/p-reference.json > $S/p-reference.log 2>&1
phase() { # name, then a test run every 20 ms in the recording folder
  cp -R $S/origin $S/p-$1; rec=$(ls -d $S/p-$1/Recordings/*/)
  [ -d "$rec" ] || exit 1
  $E resume $ARGS --store $S/p-$1 --finish --out $S/p-$1.json > $S/p-$1.log 2>&1 & pid=$!
  start=$(python3 -c 'import time;print(time.time())')
  while kill -0 $pid 2>/dev/null; do (cd "$rec" && eval "$2") && { kill -9 $pid; break; }; sleep 0.02; done
  wait $pid 2>/dev/null
  t=$(python3 -c "import time;print(round(time.time()-$start,1))")
  state=$(python3 -c "import json; print(json.load(open('${rec}recording.json'))['state'])")
  echo "$1: killed at ${t} s, state $state, left: $(ls -A "$rec" | tr '\n' ' ')"
  [ "$state" = ready ] || $E resume $ARGS --store $S/p-$1 --finish --out $S/p-$1.json > $S/p-$1-2.log 2>&1 || echo "   second finish failed: $(tail -1 $S/p-$1-2.log)"
  python3 -c "
import json,os; c=json.load(open('$S/p-reference.json')); f=json.load(open('$S/p-$1.json')); r=json.load(open('${rec}recording.json'))
print('   then finished:', r['state'], '| same text:', c['hyp']==f['hyp'], '| left:', ' '.join(sorted(os.listdir('$rec'))))"
}
phase speakers "grep -q 'Segmentation timings' $S/p-speakers.log"
phase transcript-saved 'test -f transcript.json'
phase encoding 'ls -A | grep -q "^\..*\.m4a$"'
phase m4a-written 'test -f audio.m4a'
