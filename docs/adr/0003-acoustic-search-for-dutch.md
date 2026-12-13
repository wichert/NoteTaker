# ADR 0003: Acoustic search and vocabulary scoring for Dutch use the Parakeet v3 joint, not FluidAudio's CTC models

Status: accepted; amended by measurement in M4 (December 2026, see "M4: what we measured")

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

## M4: what we measured
The fixed-decoder-state posteriorgram from the decision above **does not work** for Parakeet v3. Word lists use **transducer rescoring** of candidate spellings instead. The model, the host's models and the "core owns the algorithm" split are unchanged.

**The posteriorgram fails on continuation pieces.** A spike on FLEURS-nl took the joint for every frame against the state after the start token, and kept the top 64:
- word-initial pieces of the reference are there: 389 of 437, median log-prob −2.7;
- pieces inside a word are almost never there: 42 of 537.

A TDT joint is conditioned on the previous token. After the start token it predicts how a word begins, not how it goes on. So CTC word spotting cannot spell out a multi-piece name.

**What works: score the candidates with the model's own decoder.**
- The core finds candidates: spans of the final words that are written like a term (another spelling or a listed alternative), sound like it (a Dutch sound key: ch/g, ij/ei, z/s…), or differ only in case.
- Per candidate, it gives the host token sequences: what was written, and each way of writing the term, split into pieces like the model splits them.
  - The core does this with SentencePiece BPE by merge order (the lowest piece id first). That reproduces the model's split for 99.5% of multi-piece words; longest match gets 49.6%.
- The host (`RunScoring`) runs the decoder over a 10-token context, then over each sequence. It runs the joint for every frame × prefix of the window, and returns per-frame emit and blank log-probs over the whole vocabulary.
- The core takes the best alignment (Viterbi over the transducer lattice) and compares the term with what was written.
- **The window ends just after the next word starts, and every sequence ends with that word's first piece.** Without that, the blank frames at the end favored short spellings: 3.8% of correct words were wrongly replaced, against 0.6% with it.
- **Decision rule:**
  - spelling and alternative fixes are written without scoring;
  - a term that sounds like the words is written if it scores at most 4 (natural log) worse than what was written;
  - a term that differs only in case needs to come within 2. Names that are also words, like "Leiden" and "leiden", or "Van" and "van", stay as they are unless the audio favors the name.

**Results on FLEURS-nl test (64 min):**

| List | WER | Names written right | Terms written where not said | Speed |
|---|---|---|---|---|
| none | 7.86% | 60.7% | 3 | 59× real time |
| 273 names from the references | **7.25%** | **73.3%** | 5 | 40× |
| the same + 207 distractor names | **7.30%** | **73.3%** | 6 (3 distractors) | 36× |

**Cost.** Per candidate, scoring needs about 13 decoder states × 20 frames, for 1,400 candidates per hour with 273 terms.
- **Core ML first.** At first the host called the Core ML joint once per frame × state. Batch predictions cost 0.21 ms per call on the Neural Engine, CPU or GPU alike, and the decoder took one call per token. The 273 names cost 105 s per hour of audio (23× real time).
- **Now with Accelerate.** The host reads the decoder's and joint's fp16 weights from the compiled models (`model.mil` names each constant's offset in `weight.bin`). It runs them as matrix products (`ParakeetDecoder`, `ParakeetJoint`):
  - the decoder steps all sequences of a job together, and shares their prefixes;
  - the joint is one product over all frames × states of a candidate.
- **The cost is now 34 s per hour:**
  - 20 s re-encodes the audio, because FluidAudio's `AsrManager` keeps its encoder output to itself;
  - 8 s decoder;
  - 6 s joint.
- **Same results.** The outputs match Core ML within fp16 rounding (`ParakeetMatrixTests`). The joint now normalizes over the whole vocabulary instead of Core ML's top 64: one name less is written right, with the same boost.
- **If the weights cannot be read** (another model layout), the host falls back to Core ML.
- **The core's candidate search** computes sound keys once per span and term (12 s less per hour with 273 terms).
- This is a final-pass cost only: live text is unchanged. With 480 terms the final pass runs at 36× real time. A 25-minute recording at real time with the 273 names kept up: the largest backlog was 1.6 s, and it was done 9.2 s after Stop, with the same text as an import (`eval/README.md`).

**Fallback.** The Dutch character-level CTC model is not needed.

