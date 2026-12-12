# ADR 0003: Acoustic search and vocabulary scoring for Dutch use the Parakeet v3 joint, not FluidAudio's CTC models

Status: accepted for M4/M5 design; to be confirmed by measurement in M4 (December 2026)

## Context
The correction loop (M5) and vocabulary boosting (M4) need per-frame token scores over the audio, so the core can run CTC-WS-style keyword spotting. The design assumed we'd get CTC log-probs from FluidAudio. M0 checked this against FluidAudio 0.18.6.

## Findings
1. **The API is public.** `CtcKeywordSpotter.spotKeywordsWithLogProbs(audioSamples:customVocabulary:)` returns the full `[T][V]` log-prob matrix and the frame duration. `CtcModels` exposes the Core ML `melSpectrogram` and `encoder` models.
2. **But FluidAudio's CTC models are English.** The two variants are `FluidInference/parakeet-ctc-110m-coreml` and `FluidInference/parakeet-ctc-0.6b-coreml`, conversions of NVIDIA's English Parakeet CTC models. FluidAudio's vocabulary documentation discusses English only. Using them on Dutch audio would score Dutch words with an English acoustic model and an English tokenizer.
3. **No public multilingual Parakeet CTC model exists.** Parakeet TDT 0.6B v3, which covers Dutch, is TDT only. It was trained from a multilingual CTC checkpoint that was not released.
4. **The v3 model we already run exposes what we need.** `AsrModels` makes `encoder`, `decoder` and `joint` public `MLModel`s. The v3 joint (`JointDecisionv3`) takes one encoder frame `[1, 1024, 1]` plus a decoder state `[1, 640, 1]`, and outputs `top_k_ids` / `top_k_logits` (k = 64) next to the greedy decision.

## Decision
- **Build Dutch acoustic scores from Parakeet v3 itself.**
  - Encode the audio once.
  - Run the joint for every encoder frame (80 ms) against a fixed decoder state: the state after the blank start token.
  - Keep the top-64 log-probs per frame.
  - That gives a CTC-like posteriorgram, in the same tokenizer and language as the transcript.
- **The core owns the algorithm.** The host's `RunCtc { range }` work item returns `{frame_s, frames: [[(token_id, logprob)]]}`. The core runs CTC-WS keyword spotting on it for correction search (M5), and uses it to score vocabulary hotwords and rescore spans (M4). The same algorithm runs on every platform:
  - Apple: Core ML joint;
  - web and native: the ONNX `decoder_joint`, which already outputs full logits.
- **FluidAudio's English CTC vocabulary boosting is not used for Dutch.** Hotwords reach the final pass through the core's rescoring of the posteriorgram, and on ONNX hosts also through parakeet-rs TurboBias.

## Costs and risks
- **Cost:** about 45,000 joint calls per hour of audio. That's estimated at well under 10 s per hour on the Neural Engine, and it runs only for search and rescoring, not for every transcription. Measure in M4.
- **Context-free scores:** with a fixed decoder state the scores ignore the previous token. CTC-WS needs only per-frame token evidence, so this is expected to be good enough. Measure the term hit rate on our recordings in M4.
- **Fallback if the hit rate is poor:** a Dutch character-level CTC model (for example a wav2vec2/XLS-R Dutch fine-tune) converted to Core ML and ONNX. It's a second model download, but the core's algorithm is unchanged.
