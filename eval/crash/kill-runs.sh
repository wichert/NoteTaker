#!/bin/sh
# Kill runs (docs/release/crash-safety.md): record at 200× real time so transcription falls
# behind, SIGKILL during recording, then repeatedly during finishing; compare with a copy of the
# same interrupted recording finished without further kills.
set -u
cd "$(dirname "$0")/../.."
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
mkdir -p "${OUT:-build/crash-runs}"
S="$(cd "${OUT:-build/crash-runs}" && pwd)/kill"
ARGS="--tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --limit 100"
rm -rf $S && mkdir -p $S
$E live $ARGS --speed 200 --store $S/a --kill-after 600 --out $S/killed.json > $S/1-record.log 2>&1
echo "record: exit $? ($(tail -1 $S/1-record.log))"
cp -R $S/a $S/clean
$E resume $ARGS --store $S/clean --finish --out $S/clean.json > $S/clean.log 2>&1
echo "clean finish: exit $? ($(tail -1 $S/clean.log))"
for t in 1.5 3 5 8 12; do
  $E resume $ARGS --store $S/a --finish --out $S/x.json > $S/kill-$t.log 2>&1 &
  pid=$!; sleep $t; kill -9 $pid 2>/dev/null && w=killed || w=finished-first; wait $pid 2>/dev/null
  state=$(python3 -c "import json,glob; print(json.load(open(glob.glob('$S/a/Recordings/*/recording.json')[0]))['state'])")
  echo "finish killed after $t s: $w, state $state, $(grep -c . $S/a/Recordings/*/journal.jsonl 2>/dev/null || echo 0) journal lines, $(ls $S/a/Recordings/*/ | tr '\n' ' ')"
done
# Finish whatever the kills left (a run above may have finished it already, writing x.json).
$E resume $ARGS --store $S/a --finish --out $S/x.json > $S/final.log 2>&1 && echo "final finish: $(tail -1 $S/final.log)"
# The same audio recorded without a kill, for the segments before the kill.
[ -f $S/whole.json ] || $E live $ARGS --speed 200 --store $S/whole --out $S/whole.json > $S/whole.log 2>&1
python3 - <<PY
import json,glob
c=json.load(open("$S/clean.json")); f=json.load(open("$S/x.json"))
print("same text:", c["hyp"]==f["hyp"], "| words", c["words"], f["words"], "| segments", c["final_segments"], f["final_segments"])
for d in ["clean","a"]:
    r=json.load(open(glob.glob(f"$S/{d}/Recordings/*/recording.json")[0]))
    files=sorted(p.split("/")[-1] for p in glob.glob(f"$S/{d}/Recordings/*/*"))
    print(d, r["state"], round(r["duration"],1), files)
def segs(d):
    t=json.load(open(glob.glob(f"$S/{d}/Recordings/*/transcript.json")[0]))
    return [(round(s["start"],2), " ".join(w["text"] for se in s["sentences"] for w in se["words"])) for s in t["segments"] if s["end"] < 590]
w=segs("whole")
for d in ["clean","a"]:
    x=segs(d); print(d, "vs. uninterrupted, segments before 590 s:", "identical" if x==w else [(a,b) for a,b in zip(x,w) if a!=b][:3])
PY
