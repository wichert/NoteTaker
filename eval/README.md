# Evaluation

| What | How |
|---|---|
| Word error rate | `python3 eval/wer.py results.jsonl [--field hyp\|hyp_direct]` (no dependencies; NFC, lowercase, no punctuation) |
| Dutch FLEURS test set | `eval/fetch-fleurs.sh` → `eval/data/fleurs-nl/` |
| Our recordings | `eval/recordings/` (see its README) |

Baselines from the spike (`docs/spike-report.md`), Parakeet v3, M1 Max:

| Engine | WER through the core | Speed |
|---|---|---|
| Core ML (FluidAudio) | 7.56% | 66× real time |
| Browser, WebGPU fp16 | 7.51% | 39× real time |
| One-hour stream, Core ML, final pass | 8.0% | 59× real time |

## The app's own pipeline (M1)

`apps/apple/Tools/apple-eval` runs SttKit exactly as the app imports a file: decode to 16 kHz → Silero VAD → final pass. It reads the models from the app's folder, so open the app once first (or pass `--models DIR`).

```bash
cd apps/apple/Tools/apple-eval
swift run -c release apple-eval concat --tsv ../../../../eval/data/fleurs-nl/test.tsv \
  --audio-dir ../../../../eval/data/fleurs-nl/test --out ../../../../eval/results/concat-m1.json
```

M1 result, M1 Max, December 2026. All 364 FLEURS-nl test utterances joined into one 64.2-minute file:

| | |
|---|---|
| WER | **7.86%** (target ≤ 8.0%): 497 substitutions, 90 deletions, 72 insertions on 8,384 words |
| Speed | **59.6× real time** (target ≥ 40×): 64.6 s for 64.2 min, model loading excluded |
| Segments | 408 utterances from the VAD, longest 22.9 s |

The nightly run is still to come.

## Live recording (M2)

`apple-eval live` "records" the same joined FLEURS audio as if it came from a microphone, at `--speed` × real time. Audio goes in 100 ms chunks through `LiveRecording`: live text, then the final pass. Every `--report-every` seconds it logs the backlog (audio recorded but not yet transcribed) and the resident memory.

`--kill-after S` makes the process kill itself (SIGKILL) after S seconds of audio. `apple-eval resume --store DIR` then picks up the interrupted recording, as the app does after a relaunch. It records on, or only finishes with `--finish`.

```bash
cd apps/apple/Tools/apple-eval && swift build -c release && cd ../../../..
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
$E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --speed 1 --out eval/results/soak-m2.json
```

M2 results, M1 Max, December 2026.

**Soak test:** 64.2 minutes recorded at real time.

| | |
|---|---|
| Backlog | **flat**: 0.1 s at every minute mark, largest 1.2 s; first ten minutes 0.10 s on average, last ten 0.11 s |
| Live passes | 1,294, none skipped; capped at the last 6 s of an utterance, one at a time |
| Engine load | 214 s of ASR and VAD for 3,851 s of audio (5.6%) |
| Memory | 98–369 MB resident, no growth |
| Final text | **7.86% WER**, the same as importing the file |
| Done after Stop | 3.0 s, including writing the 64-minute `.m4a` |

**Kill test:** the first 100 utterances (19 minutes) at 10× speed, killed at 5:00 of audio, then resumed.

| | |
|---|---|
| Journal | resumed from 4:53.6 with 30 final segments: only the last 6.4 s were transcribed again |
| Recording on to the end | **7.54% WER**, identical to an uninterrupted run (same substitutions, deletions and insertions) |
| Finishing instead (`--finish`) | the 5 minutes were done 0.3 s after opening |
