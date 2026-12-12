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
  --audio-dir ../../../../eval/data/fleurs-nl/audio/test --out ../../../../eval/results/concat-m1.json
```

M1 result, M1 Max, December 2026. All 364 FLEURS-nl test utterances joined into one 64.2-minute file:

| | |
|---|---|
| WER | **7.86%** (target ≤ 8.0%): 497 substitutions, 90 deletions, 72 insertions on 8,384 words |
| Speed | **59.6× real time** (target ≥ 40×): 64.6 s for 64.2 min, model loading excluded |
| Segments | 408 utterances from the VAD, longest 22.9 s |

The nightly run is still to come.
