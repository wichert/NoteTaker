# On-device Dutch speech-to-text: research and high-level design

*December 2026*

## 1. Summary

We need a speech-to-text (STT) library for an iPhone app, a macOS app, a web app and possibly other non-Apple platforms. It must run fully on-device, handle Dutch, accept live audio and complete recordings, stream its output, and cope with recordings longer than an hour. It should also identify speakers, support a custom vocabulary, give each sentence start and end times for replay, and support a correction loop that fixes repeated errors.

**Recommendation**

- **Primary model: NVIDIA Parakeet TDT 0.6B v3.** Good Dutch accuracy (FLEURS 7.5% WER), native word timestamps, recordings up to 3 hours, the fastest Apple path (Core ML on the Neural Engine via FluidAudio), vocabulary biasing on Apple and in Rust, and ONNX builds for the web.
- **Two-pass pipeline.** A fast provisional pass gives live text. As soon as an utterance ends, an accurate pass re-transcribes it with the custom vocabulary applied, producing final text with word timestamps. No on-device Dutch model offers top accuracy, true streaming and vocabulary boosting in one pass today.
- **Speaker identification:** LS-EEND for live labels (up to 10 speakers), and pyannote Community-1 to re-cluster at checkpoints and at the end.
- **Required LLM correction pass:** an on-device LLM (Apple Foundation Models on Apple, an open model elsewhere) proposes word-level fixes. They go through the same accept/reject flow as user corrections.
- **Architecture: a shared Rust core with native inference.** All pipeline logic lives in one portable Rust core. It is exposed to Swift and Kotlin via UniFFI and to the web via WASM. Models run on each platform's native accelerator: Core ML on Apple, WebGPU in the browser, ONNX Runtime elsewhere.

### Scope decisions

| Topic | Decision |
|---|---|
| Platforms | iOS 27+, macOS 27+, web, and possibly Android/desktop |
| Audio | Meetings (many speakers, >1 h) and interviews (2–3 speakers); good recordings at 44.1 kHz or better, never telephone audio |
| Language | Netherlands Dutch (must); Dutch/English mixing (should, lower quality acceptable); Flemish out of scope |
| Models | Downloaded on first use, cached locally |
| LLM correction | Required |

## 2. Requirements

| Requirement | Level | How the design meets it |
|---|---|---|
| Live audio and complete recordings as input | Must | One pipeline; a file is a source that runs faster than real time |
| Streaming output | Must | Event stream of volatile, then final, segments |
| On-device | Must | All models run locally; download on first use only |
| Dutch | Must | Parakeet v3 (nl); Apple DictationTranscriber as instant-start fallback |
| Speaker identification | Should | LS-EEND live, pyannote Community-1 offline re-clustering |
| Long recordings (>1 h) | Must | Chunks bounded by pauses (voice activity detection), checkpoints on disk, resumable |
| Custom vocabulary | Should | CTC keyword-spotting boost in the core, plus engine hotwords |
| Start/end time per sentence | Should | Word timestamps from the model, grouped into sentences |
| Find and fix repeated errors | Should | Text, phonetic and acoustic search, then targeted reprocessing |
| LLM correction pass | Must (scope decision) | Structured word-span proposals with guardrails |

## 3. Model research

### 3.1 Candidates with Dutch support

| Model | Dutch quality | Streaming | Timestamps | Vocabulary biasing | Size and runtimes | License |
|---|---|---|---|---|---|---|
| **NVIDIA Parakeet TDT 0.6B v3** | FLEURS 7.5% WER, MLS 12.8%, CoVoST 6.5% | Chunked (sliding window) only | Native word and segment | CTC keyword boost (FluidAudio, batch only); hotwords (parakeet-rs) | 0.6B. Core ML on the Neural Engine via FluidAudio (~190× real time on M4 Pro); ONNX int8 and WebGPU builds; parakeet-rs (Rust) | CC-BY-4.0 |
| **NVIDIA Nemotron 3.5 ASR streaming 0.6B** (June 2026) | nl-NL in the top ("transcription-ready") tier; FLEURS 11.5–14.0% depending on latency | Native cache-aware streaming, 80 ms–1.12 s chunks | Not documented | Hotwords via parakeet-rs | 0.6B. NeMo-Speech.cpp (GGUF), parakeet-rs; Apple port immature | OpenMDW-1.1 |
| **OpenAI Whisper large-v3 / v3-turbo** | Strong (MLS ~12.1%, CoVoST ~6.0%); Dutch fine-tunes exist | Pseudo-streaming over 30 s windows | Word timestamps derived after decoding (less precise) | Prompting only (weak); custom vocabulary in Argmax's paid Pro SDK | 0.8–1.6B. WhisperKit (Core ML), whisper.cpp, transformers.js WebGPU (word timestamps unreliable on WebGPU) | MIT |
| **Mistral Voxtral Mini 4B Realtime** | Dutch is one of 13 languages; little Dutch evidence, and one study favours Whisper | Native streaming, 80 ms–2.4 s | Unclear | No | 4B. Fine on a Mac (MLX, ExecuTorch, Core AI on macOS 27), heavy for iPhone; WebGPU demo | Apache-2.0; already deprecated in favour of a v3 |
| **Apple DictationTranscriber / SFSpeechRecognizer** | nl-NL on-device (checked on macOS 27.2) | Native | Per result/word (`audioTimeRange`) | `contextualStrings`, custom language model | Built into the OS, no download; Apple only; lower accuracy | OS |
| ~~Apple SpeechTranscriber~~ | **No Dutch** (checked on macOS 27.2: 45 locales, none Dutch) | | | | | |

Excluded: Moonshine and Kyutai STT (no Dutch), Vosk (dated accuracy).

**Notes on the numbers**

- Most figures come from model cards and the Canary/Parakeet paper. On standard Dutch read-speech sets, Whisper large-v3 and Parakeet v3 land within about a point of each other.
- Parakeet's MLS and Common Voice training data overlap with those benchmarks, so FLEURS is the fairer comparison.
- Our own meeting and interview recordings decide the final choice (see section 6).

### 3.2 Apple's built-in recognizers (checked on this Mac, macOS 27.2)

| Framework | Dutch on-device | Notes |
|---|---|---|
| `SpeechTranscriber` (SpeechAnalyzer) | No | 45 locales, no `nl` |
| `DictationTranscriber` (SpeechAnalyzer) | Yes: nl-NL, nl-BE | Supports `AnalysisContext.contextualStrings` |
| `SFSpeechRecognizer` | Yes: nl-NL, `supportsOnDeviceRecognition == true` | Older API |

The Swift script used for this check is in appendix A, so anyone can rerun it.

### 3.3 Speaker identification (diarization)

The models below are language-independent.

| Model | Mode | Notes |
|---|---|---|
| **pyannote Community-1** (segmentation, WeSpeaker embeddings, VBx clustering) | Offline | The most accurate option. Core ML in FluidAudio; ONNX in sherpa-onnx and parakeet-rs |
| **LS-EEND** | Streaming | Up to 10 speakers, 100 ms updates; in FluidAudio. **Chosen for live meetings** |
| NVIDIA Sortformer | Streaming | Capped at 4 speakers; NVIDIA Open Model License. Not suitable for meetings |
| Argmax SpeakerKit | Offline | pyannote-based; exposes speaker centroid embeddings for matching speakers across runs |

### 3.4 Runtimes and SDKs

| Project | Language | What it gives us |
|---|---|---|
| **FluidAudio** | Swift, Apache-2.0 | Parakeet v3 in Core ML; voice activity detection (VAD); streaming and offline diarization; vocabulary boost through CTC keyword spotting (1–230 terms, using a second 110M encoder); iOS and macOS |
| **parakeet-rs** | Rust, MIT/Apache-2.0, v0.5.0 (Dec 2026) | Parakeet TDT v3, Nemotron 3.5 streaming, diarization; **hotword biasing on TDT and streaming models**; ONNX Runtime or a pure-Rust burn backend |
| **sherpa-onnx** | C++ with Rust/Swift bindings | iOS, macOS and WASM builds; VAD, diarization, transducer hotwords, a streaming keyword spotter. Parakeet support for hotwords and keyword spotting is unverified |
| **WhisperKit / Argmax** | Swift | Whisper in Core ML; SpeakerKit. Custom vocabulary and live diarization are in the paid Pro SDK |
| **Browser** | JS/WASM | onnxruntime-web on WebGPU with Parakeet v3 ONNX (community "Parakeet Web" builds), or transformers.js Whisper. WebGPU needs Chrome/Edge or a recent Safari; the model is a 0.6–1 GB first-use download |

### 3.5 On-device LLM for the correction pass

- **Apple: the Foundation Models framework**, the on-device model behind Apple Intelligence. A secondary source lists Dutch among the 16 Apple Intelligence languages in iOS 27. Confirm with `SystemLanguageModel.isSupported` on a Dutch-language device. It needs Apple Intelligence hardware with the feature turned on, and it supports guided generation into a fixed schema.
- **Fallback and web:** a small open instruct model (1–4B) that handles Dutch: llama.cpp or MLX natively, WebLLM on WebGPU in the browser. Choose it in the evaluation spike.

### 3.6 Conclusions

1. **Parakeet TDT v3 is the best primary model** on accuracy, timestamps, long-form support, speed on Apple hardware, vocabulary biasing and portability.
2. **One pass can't do it all.** No on-device Dutch setup gives top accuracy, true streaming and vocabulary boosting at once, hence the two-pass design.
3. **Apple DictationTranscriber is the instant-start engine.** It needs no download and supports Dutch, so the app can transcribe while models download. It cannot be the primary engine.
4. **Nemotron 3.5 streaming is the one to watch** for true low-latency Dutch streaming. Its Dutch WER is currently worse than Parakeet's, so it stays behind the engine interface as an option.

## 4. High-level design

### 4.1 Principles

- **The recording is the source of truth.** The original audio (44.1 kHz+) is kept append-only on disk, for replay and for reprocessing. Models get a 16 kHz mono copy.
- **The transcript is a document with revisions**, not a log. Segments move from `volatile` to `final` to `revised`. User edits are locked, so reprocessing and the LLM never overwrite them.
- **Engines are pluggable**; the pipeline logic is platform-neutral.
- **Live streams and files share one pipeline.** A file is just a source that runs faster than real time.

### 4.2 Pipeline

```
AudioSource (mic | stream | file, 44.1 kHz+)
  → RecordingStore (original audio, append-only, sample-indexed)
  → Resampler (16 kHz mono f32 for the models)
  → VAD (Silero) → utterance segmenter (pause-based, max ~20–30 s)
      ├─ Pass 1 (live): streaming engine → volatile words ─────────┐
      └─ Pass 2 (per closed utterance): accurate engine             │
           + vocabulary boost → final words with timestamps         │
  → Diarizer (LS-EEND live labels; pyannote re-cluster at checkpoints and end)
  → Sentence builder (punctuation + word times → sentences)         │
  → Transcript store (revisions, locks) ◄──────────────────────────┘
  → LLM correction pass (per finalized block → proposals)
  → Event stream to the app
```

- **Pass 1 (live):** Parakeet v3 over a sliding window by default. Apple DictationTranscriber while models download, and Nemotron 3.5 streaming as a later option.
- **Pass 2 (accurate):** Parakeet v3 in batch mode on each closed utterance, with some left context and the vocabulary boost. On the Neural Engine it should finish well under a second after the utterance ends.
- **Complete recordings:** skip pass 1. Run pass 2 and offline diarization over the VAD chunks, emitting results as each chunk finishes.

### 4.3 Long recordings (>1 h)

- Process in chunks bounded by pauses. The full audio is never in memory, and the model never attends over the whole file.
- Checkpoint the transcript and diarization state to disk, so processing resumes after the app is killed, which matters on iOS.
- Keep speaker identity consistent across chunks with speaker embedding centroids. Re-cluster at checkpoints and at the end, and emit `speakerRelabeled` events.
- iOS: use a background audio session for live capture, and watch the thermal state to fall back to a cheaper pass 1.

### 4.4 Data model (one JSON schema for all platforms)

```
Recording   { id, sampleRate, duration, audioRef }
Transcript  { recordingId, revision, vocabularyVersion, speakers[], segments[] }
Segment     { id, speakerId, start, end, status: volatile|final|revised, locked, sentences[] }
Sentence    { start, end, text, words[] }           // the replay unit: seek to start, stop at end
Word        { id, text, start, end, confidence, source: asr|user|correction|llm }
Speaker     { id, label, embeddingCentroid }
Vocabulary  { terms: [{ text, aliases[], weight }] } // per user or project
Correction  { id, wrong, right, exampleSpan, origin: user|llm, status: proposed|accepted|rejected }
```

### 4.5 Public API (same shape on every platform)

- `Session.start(source, options)` returns an async event stream: `AsyncStream` in Swift, `ReadableStream`/async iterator in JS, `Flow` in Kotlin.
- Events: `segmentUpdated`, `segmentFinalized`, `speakerRelabeled`, `correctionProposed`, `progress`, `error`.
- `transcribe(file, options)` returns the same event stream.
- `vocabulary.add/remove`, `transcript.edit(span, text)`.
- `corrections.propose(span, rightText) → [Candidate]`, `corrections.apply(candidates)`.
- `ModelStore.ensure(models, progress)`: first-use download with local caching, checksums and versioning.

### 4.6 Correction loop: find and fix repeated errors

1. The user selects a wrong span (for example "fluid audio") and types the right text ("FluidAudio"). The span becomes a locked user edit.
2. The right text goes into the vocabulary, with the wrong text as an alias, so future recordings benefit too.
3. **Candidate search** over the whole recording:
   - **Text:** exact and fuzzy matches of the wrong form, plus Dutch phonetic matches in the transcript.
   - **Acoustic:** CTC keyword spotting (the CTC-WS method) of the new term against the recording's audio. This also finds places where the term was misheard *differently*. Model outputs (log-probabilities) are recomputed on demand, which is fast on the Neural Engine, or cached as the top few candidates per frame, a few MB per hour.
4. **Reprocess** only the candidate utterances with pass 2 and the updated vocabulary, then diff old and new words.
5. **Review:** the user accepts or rejects each proposed change, or changes above a confidence threshold are applied automatically. Accepted changes produce `revised` segments; locked segments are never touched.

### 4.7 LLM correction pass

- **When:** per finalized block (a few minutes of segments, with the previous block as context), and once more over the whole transcript at the end.
- **Input:** segment text with word IDs and confidences, the vocabulary, and corrections accepted earlier.
- **Output:** structured word-span replacements, `{ wordIds, replacement, reason }`, in a fixed JSON schema (guided generation in Foundation Models, grammar-constrained output elsewhere). The LLM never rewrites free text, so timestamps stay valid: replacement words inherit the time span of the words they replace.
- **Targets:** vocabulary terms the ASR missed, inconsistent spelling of names, obvious homophone errors, and casing and punctuation of English terms.
- **Flow:** proposals go through the same accept/reject flow as user corrections. An accepted LLM proposal becomes a `Correction` and triggers the find-and-fix search in 4.6.
- **Guardrails:**
  - Never touch locked segments.
  - Reject proposals that change more than N words.
  - Reject proposals that fail an acoustic check: the CTC score of the new words against the audio must not be much worse than that of the old words.

### 4.8 Platform architecture: shared Rust core

All pipeline logic lives in a portable Rust core, and inference stays native per platform. Accuracy and speed therefore match a separate build per platform, while behaviour is identical everywhere.

**A core that does no I/O ("sans-IO").** The core is a state machine with no threads, no async runtime, and no file or network access:

1. The host feeds it audio and engine results.
2. The core returns events plus **work items**: `RunAsr { utterance, range, vocabulary }`, `RunDiarization`, `RunCtc`, `RunLlm`.
3. The host runs each work item on its own engine and accelerator, and hands the result back.

This keeps a Rust async runtime out of the UniFFI and WASM boundaries, and leaves threading, the Neural Engine or WebGPU, and background execution to each platform.

**Engine contracts.** Each platform implements these, and all outputs are plain data:

| Contract | Signature | Notes |
|---|---|---|
| `Asr` | `transcribe(audio16k, hotwords) → words { text, start, end, confidence }` | Pass 1 and pass 2 |
| `Ctc` | `logprobs(audio16k) → frames × tokens (top-k)` | Feeds the core's keyword spotting: vocabulary boost and acoustic search |
| `Vad`, `Segmentation`, `SpeakerEmbedding` | raw model outputs | Clustering and reconciliation happen in the core |
| `Llm` | `generate(prompt, jsonSchema) → json` | Prompts, schema and proposal validation live in the core |
| `Storage` | append-only audio and checkpoints | File system on native platforms, OPFS in the browser |

**Crates and packages**

| Package | Contents |
|---|---|
| `stt-core` (Rust) | Data model and JSON schema; utterance segmentation; volatile/final stabilization; sentence builder; diarization clustering and relabeling; transcript revisions and locks; vocabulary; correction search (text, Dutch phonetic, CTC-WS keyword spotting); LLM prompt building and proposal validation; checkpoint format |
| `stt-engines-native` (Rust) | Reference engines: parakeet-rs (Parakeet v3, Nemotron 3.5, hotwords), Silero VAD and pyannote via ONNX Runtime, an LLM via llama.cpp. Used on Android, on desktop, and for tests and CI on Linux |
| `stt-ffi` → **SttKit** (Swift package) | An xcframework via UniFFI, which also gives Kotlin for Android. Swift engine adapters: FluidAudio (Parakeet v3 Core ML, CTC encoder, pyannote, LS-EEND), DictationTranscriber (instant start), Foundation Models (LLM) |
| `stt-wasm` → **npm package** | wasm-bindgen; runs in a Web Worker, with audio through an AudioWorklet. TypeScript engine adapters: onnxruntime-web/WebGPU (Parakeet v3, CTC, Silero, pyannote) and WebLLM. Worth testing: parakeet-rs's burn/wgpu backend compiled to WASM, which would move web inference into Rust too |

**Building blocks to reuse**

- **parakeet-rs:** Parakeet v3 and Nemotron 3.5 inference with hotword biasing (TurboBias) on native non-Apple targets.
- **FluidAudio:** the Apple engines, and its Swift CTC keyword-spotting code as the reference for the Rust port.
- **NeMo CTC-WS** (Python reference implementation and paper): there is no ready-made Rust CTC word spotter. The algorithm is small (a token trie plus dynamic programming over CTC log-probabilities), so porting it is a bounded task. Having it in the core makes boosting and acoustic search identical on every platform.
- **sherpa-onnx:** a fallback source of VAD and diarization ONNX models.
- **Dutch phonetic matching:** a rule-based Dutch phonetic key written in Rust, or a G2P model. Avoid espeak-ng because of its GPL license.

**Consistency across platforms.** One golden test corpus runs against every engine set (native, Apple, web) in CI. The core's outputs (sentences, timestamps, corrections) must match within set tolerances.

## 5. Risks

| Risk | Mitigation |
|---|---|
| Foundation Models' Dutch support and device coverage (Apple Intelligence hardware, feature turned on) | Check `isSupported` in the spike; keep an open-model fallback |
| First-use download (0.5–1 GB ASR, plus the LLM fallback if used) | Show progress, use DictationTranscriber until the download finishes, cache with versioning |
| Licenses | Parakeet CC-BY-4.0 needs attribution; review the OpenMDW-1.1 terms for Nemotron |
| Web: WebGPU availability; WASM on CPU only is slow for a 0.6B model | Feature-detect, show clear "not supported" states, test in Safari early |
| Cost of a shared core: Rust skills, UniFFI/wasm-bindgen build pipelines, the CTC-WS port | Core spike first (section 6); keep engine adapters thin |
| Core ML, ONNX and WebGPU conversions of the same model give slightly different output | Measure it with the golden corpus; set tolerances |
| Quality of Dutch/English mixing within one sentence is unknown | Accepted as a "should"; covered by a few test samples |

## 6. Evaluation plan (first spike)

- **Test set:**
  - Our own meeting and interview recordings at 44.1 kHz+, including a meeting over 1 h with 5+ speakers and a few Dutch/English mixed samples.
  - FLEURS-nl, Common Voice-nl, and CGN if licensed.
- **Metrics:**
  - Accuracy: normalised WER; word and sentence timestamp error; diarization error rate (DER).
  - Performance: real-time factor and peak memory on iPhone (A17/A18) and M-series Macs; battery and thermal behaviour over a 1 h live session.
  - Corrections: vocabulary-term hit rate; precision and recall of LLM proposals.
- **Engines to compare:** Parakeet v3 on each runtime (FluidAudio Core ML, parakeet-rs ONNX, onnxruntime-web WebGPU); Whisper large-v3-turbo (WhisperKit); Apple DictationTranscriber; Nemotron 3.5 streaming (parakeet-rs).
- **Core spike:** a minimal `stt-core` with the work-item loop, exposed through UniFFI and WASM. It proves the round trip and measures its overhead on iPhone and in Chrome and Safari.
- **LLM:** Foundation Models' Dutch support and correction quality, compared with one open fallback model.

## Appendix A: Apple Dutch locale check

Run it with `swift check.swift` on a Mac with macOS 26 or later:

```swift
import Speech
import Foundation

if #available(macOS 26.0, *) {
  let sem = DispatchSemaphore(value: 0)
  Task {
    let s = await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }.sorted()
    print("SpeechTranscriber nl:", s.filter { $0.hasPrefix("nl") }, "count:", s.count)
    let d = await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) }
    print("DictationTranscriber nl:", d.filter { $0.hasPrefix("nl") }, "count:", d.count)
    sem.signal()
  }
  sem.wait()
}
let r = SFSpeechRecognizer(locale: Locale(identifier: "nl-NL"))
print("SFSpeechRecognizer nl-NL on-device:", r?.supportsOnDeviceRecognition ?? false)
```

Result on macOS 27.2 (December 2026): SpeechTranscriber has no Dutch (45 locales); DictationTranscriber has nl-NL and nl-BE; SFSpeechRecognizer supports nl-NL on-device.

## Appendix B: Sources

**Models**
- Parakeet TDT 0.6B v3 model card: https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3
- Canary-1B-v2 & Parakeet-TDT-0.6B-v3 paper: https://arxiv.org/pdf/2509.14128
- Nemotron 3.5 ASR streaming 0.6B model card: https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b
- Voxtral Transcribe 2 announcement: https://mistral.ai/news/voxtral-transcribe-2
- Voxtral Mini 4B Realtime model card: https://huggingface.co/mistralai/Voxtral-Mini-4B-Realtime-2602
- Voxtral deprecation notice: https://docs.mistral.ai/models/voxtral-mini-transcribe-realtime
- Dutch ASR comparison (Welzijn.AI study): https://arxiv.org/pdf/2508.08684v3
- Vlotspraak Dutch Whisper fine-tune (self-reported numbers): https://huggingface.co/codesparktech/vlotspraak-dutch-asr

**Apple**
- WWDC25, SpeechAnalyzer: https://developer.apple.com/videos/play/wwdc2025/277/
- DictationTranscriber: https://developer.apple.com/documentation/speech/dictationtranscriber
- contextualStrings only works with DictationTranscriber: https://developer.apple.com/forums/thread/801877
- audioTimeRange behaviour: https://developer.apple.com/forums/thread/795798
- Apple Intelligence for developers (WWDC26): https://developer.apple.com/wwdc26/guides/apple-intelligence/
- Apple Intelligence languages in iOS 27 (secondary source): https://www.macobserver.com/tips/round-ups/apple-intelligence-managed-environment-what-apple-published/
- Foundation Models language restriction (older report): https://developer.apple.com/forums/thread/805378

**Runtimes and SDKs**
- FluidAudio: https://github.com/FluidInference/FluidAudio
- FluidAudio custom vocabulary: https://docs.fluidinference.com/asr/custom-vocabulary.md
- parakeet-rs: https://docs.rs/crate/parakeet-rs
- sherpa-onnx: https://k2-fsa.github.io/sherpa/onnx/
- sherpa-onnx hotwords: https://csukuangfj.github.io/sherpa/onnx/hotwords/index.html
- sherpa-onnx Rust bindings: https://docs.rs/sherpa-onnx
- WhisperKit: https://github.com/argmaxinc/WhisperKit
- SpeakerKit: https://www.argmaxinc.com/blog/speakerkit
- transformers.js WebGPU timestamp issue: https://github.com/huggingface/transformers.js/issues/1590
- Remotion whisper-webgpu: https://www.remotion.dev/docs/whisper-webgpu
- Parakeet v3 ONNX for the browser: https://huggingface.co/Olicorne/parakeet-tdt-0.6b-v3-ultra-onnx
- Parakeet v3 ONNX for WebGPU: https://huggingface.co/striimit/parakeet-tdt-0.6b-v3-webgpu
- Voxtral Realtime WebGPU demo: https://huggingface.co/spaces/shreyask/Voxtral-Mini-Realtime-WebGPU
- Voxtral Realtime MLX build: https://huggingface.co/mlx-community/Voxtral-Mini-4B-Realtime-2602-fp16

**Vocabulary biasing**
- CTC-based word spotter (CTC-WS): https://arxiv.org/abs/2406.07096
- Streaming extension of CTC-WS: https://arxiv.org/pdf/2605.18222
