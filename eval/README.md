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

The Apple evaluation CLI (`apps/apple/Tools/apple-eval`) and the nightly run arrive in M1.
