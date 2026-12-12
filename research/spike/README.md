# STT spike: shared Rust core + Dutch Parakeet v3 benchmark

> **Archived spike.** This is the spike as it ran in December 2026, copied without its downloaded data, models and build output. Paths in the commands below refer to the spike's own layout. The product code that grew from it lives in `stt/` and `apps/`.


*December 2026, run on an M1 Max (64 GB), macOS 27.2*

The spike tests two things from the design:
1. Whether a sans-IO Rust core works unchanged from Rust, Swift (UniFFI), Node and the browser (WASM), and what it costs.
2. How Parakeet TDT 0.6B v3 does on Dutch, on Apple's Core ML (FluidAudio) and on ONNX Runtime (parakeet-rs), when it runs through that core.

## Results

### 1. The shared core works everywhere, and its cost is negligible

The test pushes one hour of synthetic speech-like audio in 20 ms chunks (180,000 calls), and a fake engine answers every work item. All four hosts produce **identical output**: 1,931 work items, 502 final segments, 2,604 words.

| Host | Per 20 ms chunk | Per hour of audio |
|---|---|---|
| Rust (native) | 0.38 µs | 0.07 s |
| WASM in Node 26 | 0.92 µs | 0.16 s |
| WASM in the browser (Chromium) | 0.87–0.94 µs | 0.16 s |
| Swift via UniFFI | 4.3 µs | 0.78 s |

The real-time budget per chunk is 20,000 µs, so even the Swift bridge uses about 0.02% of it. Swift is the slowest because UniFFI copies records through a byte buffer. If that ever matters, push 100 ms chunks or pass audio by pointer.

### 2. Dutch accuracy: Core ML, fp32 ONNX and our fp16 ONNX match NVIDIA's number; the published int8 ONNX export does not

The data is Dutch FLEURS test: 364 utterances, 58 minutes. WER is computed with `bench/wer.py`: lowercase, punctuation removed.

| Engine | Through the core | Direct (whole file) | Speed (through the core) | Peak memory |
|---|---|---|---|---|
| **FluidAudio, Core ML** (int8 encoder) | **7.56%** | 7.53% | **66× real time** | **130 MB** |
| parakeet-rs, **ONNX fp32**, CPU | **7.56%** | 7.61% | 16× real time | 2.9 GB |
| parakeet-rs, **ONNX fp16** (our conversion), CPU | **7.55%** | 7.61% | 11× real time\* | 4.6 GB\* |
| **Browser: ONNX fp16 on WebGPU** (onnxruntime-web 1.31) | **7.51%** | 7.60% | **39× real time** (45× whole file) | |
| parakeet-rs, ONNX int8, CPU | 9.66% | 9.41% | 36× real time | 1.5 GB |

NVIDIA publishes 7.48% for this set.

- **Splitting at pauses, with 4 s of left context, costs almost nothing:** +0.03 points on Core ML, +0.25 on ONNX.
- **The 2-point gap comes from that export's int8 quantization.** The fp32 export of the same model, through the same parakeet-rs code and the same core, scores exactly what Core ML scores: 7.56%. So parakeet-rs and the core are fine.
  - The int8 errors are acoustic confusions ("wees" → "wie is", "afwijst" → "afweest"). It is worse than Core ML on 137 utterances and better on 60.
  - FluidAudio's int8 Core ML encoder loses nothing, so int8 can be done without loss; that ONNX export's quantization just isn't.
  - fp32 is not shippable to a browser: a 2.5 GB download, 2.9 GB of memory, and only 16× real time on CPU.
  - **Our fp16 conversion keeps the full accuracy:** 7.55%, and 359 of 364 transcripts are identical to fp32. It is a 1.27 GB download (half of fp32) and the natural format for WebGPU, so **it is the candidate model for the browser**.
  - \*Its CPU speed and memory don't mean much. ONNX Runtime's CPU backend has few fp16 kernels, so it converts back to fp32 at run time. That makes it slower than fp32 on CPU and uses more memory. On native CPU targets, use fp32 (or a better int8). The number that matters for fp16 is WebGPU speed in a browser; see section 2a.
  - The conversion is `bench/to_fp16.py`, built on onnxconverter-common. It needed two fixes:
    - Run shape inference file-to-file first, because the encoder is over protobuf's 2 GB limit.
    - Keep the nodes that compute only from the integer length input in fp32. fp16 stores whole numbers exactly only up to 2048, and frame counts go past that.
  - This is the "engine drift" check from the design, and it caught a real problem in the published int8 export. Any future export (better int8, WebGPU builds) gets the same check: accept it only if it stays within about 0.2 points of 7.56%.
- **parakeet-rs's CoreML execution provider is slower than CPU for Parakeet,** per its source code, because the ONNX graphs have dynamic shapes. This confirms that Apple should use FluidAudio's native Core ML models, not ONNX Runtime.

### 2a. In the browser, fp16 on WebGPU through the WASM core keeps the accuracy at 39× real time

`web/parakeet-webgpu.html` runs Parakeet v3 in Chromium 156 (the app's browser pane) with onnxruntime-web 1.31, using an Apple GPU through WebGPU (Metal):
- Mel features (`nemo128.onnx`) run on WASM, as does the TDT greedy decoder (fp32 decoder/joint, one step per frame, written in JS).
- The fp16 encoder runs on WebGPU.
- In `?mode=core` and `?mode=concat`, the page drives `stt-core` compiled to WASM (`core/stt-wasm/pkg-web`) the same way the Rust and Swift hosts drive it:
  - it pushes 20 ms chunks;
  - it runs each `RunAsr` work item on the WebGPU engine;
  - it returns SentencePiece tokens with frame times (80 ms per frame) and confidences.
- `?mode=direct` transcribes each utterance as one file.
- `web/server.cjs` serves the spike folder with the cross-origin headers that threaded WASM needs. It writes each run to `results/<out>.jsonl` and `results/<out>.summary.json`.

| | |
|---|---|
| WER through the WASM core | **7.51%**; native fp16 through the core: 7.55%; Core ML: 7.56% |
| WER, whole file per utterance | 7.60%; native fp16: 7.61% |
| Segmentation | **Identical to the native hosts**: the same 430 segments on FLEURS, and the same 427 segments and 1,808 work items on the one-hour stream |
| Same transcript as native fp16 through the core | 332 of 364. The differences are single words, mostly names ("Leth"/"Ledon"). They come from the different mel front end and the fp32 decoder. |
| Speed through the core | **39× real time**: 58 min in 89 s; the 4 s of left context per segment costs a little |
| Speed, whole file | 45× real time: 58 min in 78 s |
| Core itself (WASM) | 0.18 s for the whole test set |
| Encoder on WebGPU | 55–63× real time |
| Decoder on WASM | 24% of the time: about 43,000 sequential single-frame calls |
| Model load from a local server | 3.6–4.6 s, plus 0.2–1.2 s of shader warm-up |

The one-hour recording in the browser (64 min, the same `concat` test as section 3):

| | Speed | WER | Notes |
|---|---|---|---|
| Final pass only | **34× real time** (114 s) | **7.63%** | 427 segments, longest 24.1 s; core 0.2 s |
| Live + final pass | 10.4× real time (370 s) | 7.63% | 1,381 live work items, the same as the Core ML host |

- **The web path is viable on a Mac:** full Dutch accuracy through the same core, with the same segments and sentence timestamps as the native hosts. At 34–39× real time it is fine for file transcription. With the live pass it still has 10× headroom.
- **On the same one-hour stream, the browser scores 7.63% and Core ML 8.0%,** with identical segments, so the difference is in the models. On short utterances they are equal (7.51% vs 7.56%). The cause wasn't investigated, and native fp16 wasn't run on the hour.
- **The decoder is the next bottleneck.** Ways to speed it up:
  - batch the joint over frames;
  - run the prediction network only when a token is emitted;
  - move the loop into the Rust/WASM core, so it doesn't cross from JS into ORT for each frame.
- **Not measured yet:**
  - The 1.27 GB first download over a real network, and caching it in OPFS.
  - Safari speed, and machines without a fast GPU. Safari 27.2 does run the page (whole file per utterance). Its transcripts are character-for-character identical to Chromium's on all 364 utterances (7.60%), so accuracy carries over. Its speed in `results/fleurs-webgpu-safari.summary.json` (5×) comes from a throttled run and is not a measurement.

### 3. A one-hour recording works; the live pass triples the compute

The test concatenates all 364 utterances, with 1 s of silence between them, into one 64-minute recording.

| Engine | Speed | WER | Peak memory | Notes |
|---|---|---|---|---|
| Core ML, final pass only | 59× real time | 8.0% | 660 MB | 427 segments, longest 24.1 s |
| Core ML, live + final pass | 19× real time | 8.0% | 655 MB | 1,381 live work items |
| ONNX int8, final pass only | 30× real time | 10.0% | 1.7 GB | |

- The core spent 0.8 s on the whole hour, on top of inference.
- The live pass re-transcribes the open utterance every 2 s. On an M1 Max that's still 19× real time, but on an iPhone it may be tight. Options:
  - Cap the live window to the last 5–8 s.
  - Lengthen the interval.
  - Use a dedicated streaming model (Nemotron 3.5) for pass 1.
- Memory in this spike includes the whole recording held in RAM by the host (about 250 MB for an hour). The real design reads it from disk.

### 4. The energy segmenter is a stand-in, as planned

The first segmenter used a fixed energy floor. On FLEURS's very quiet recordings it treated soft speech as silence, raised its noise estimate from that speech, and lost half a sentence. The fixes:
- hysteresis;
- a noise floor estimated only outside utterances, ignoring digital silence;
- a lower absolute floor;
- left context, with the split between segments halfway through the silence gap.

With these it works on FLEURS, but it is not production quality. **Silero VAD as a host work item stays in the design.**

## What the spike did not cover

- **iPhone:** needs the iOS Rust targets (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`), an iOS xcframework slice and a device. Not measured.
- **Safari speed:** not measured; the one Safari run was throttled. Its transcripts match Chromium's exactly.
- **Parakeet in the browser:** measured in Chromium on this Mac only (see 2a).
- **Not built:** diarization, vocabulary boosting (CTC keyword spotting), the LLM pass.
- **Our own recordings:** not tested yet; see `recordings/README.md`.

## Build notes (problems found)

- **uniffi-bindgen 0.33 hangs in its code-formatting step:** run it with `--no-format --metadata-no-deps`.
- **wasm-pack 0.10.3 is too old:**
  - It can't read inherited workspace fields (`edition.workspace = true`), so the WASM crate lists them literally.
  - Its bundled `wasm-opt` can't parse modern WASM, so it is turned off in `stt-wasm/Cargo.toml`.
  - Upgrading wasm-pack fixes both.
- **ONNX Runtime from the ort crate:** the prebuilt library needs clang's runtime library (`___isPlatformVersionAtLeast`), which `core/.cargo/config.toml` links.
- **FluidAudio 0.18.6 differs from its README:** `AsrManager.transcribe` takes a `TdtDecoderState`. `downloadAndLoad(to:)` stores the models in the *parent* of the given directory.

## Layout

```
core/                 Cargo workspace
  stt-core/           sans-IO core: segmenter, work items, token→word, sentences (7 unit tests)
  stt-wasm/           wasm-bindgen wrapper (pkg-node/, pkg-web/)
  stt-bench/          native host: round trip; Parakeet v3 ONNX engine (--features parakeet)
  uniffi-bindgen/     binding generator
apple/
  build-xcframework.sh  stt-core → SttCoreFFI.xcframework + Swift bindings
  AppleBench/         SwiftPM: FluidAudio engine + SttKit (generated bindings)
  roundtrip/          Swift round-trip host
web/                  Node and browser round-trip hosts; parakeet-webgpu.html + server.cjs (browser ASR benchmark)
bench/wer.py          WER scorer (no dependencies)
data/fleurs-nl/       FLEURS Dutch test set (downloaded)
models/               Parakeet v3: ONNX int8 and Core ML (downloaded, ~1.1 GB)
results/              all raw outputs (JSONL/JSON)
recordings/           put our own recordings here
```

## How to rerun

```sh
# core tests and round trip
cd core && cargo test -p stt-core && cargo run --release -p stt-bench -- roundtrip --minutes 60

# Swift bindings + Apple benchmark (downloads the Core ML models on first run)
apple/build-xcframework.sh
(cd apple/AppleBench && swift build -c release)
apple/AppleBench/.build/release/apple-bench fleurs --tsv data/fleurs-nl/test.tsv \
  --audio-dir data/fleurs-nl/test --out results/fleurs-coreml.jsonl --models models/fluidaudio --direct
python3 bench/wer.py results/fleurs-coreml.jsonl

# ONNX benchmark
(cd core && cargo build --release -p stt-bench --features parakeet)
core/target/release/stt-bench fleurs --tsv data/fleurs-nl/test.tsv --audio-dir data/fleurs-nl/test \
  --model-dir models/parakeet-v3-onnx --out results/fleurs-onnx.jsonl --direct

# browser benchmark (WebGPU): start the server, then open the page (add ?limit=5 for a quick check)
(cd web && npm install)
node web/server.cjs 8766 results/webgpu-default.jsonl
#   http://127.0.0.1:8766/web/parakeet-webgpu.html?mode=core&direct=1&out=webgpu-core
#   http://127.0.0.1:8766/web/parakeet-webgpu.html?mode=concat&out=webgpu-concat      (&live=1 for the live pass)
#   http://127.0.0.1:8766/web/parakeet-webgpu.html?mode=direct&out=webgpu-fp16
python3 bench/wer.py results/webgpu-core.jsonl
python3 bench/wer.py results/webgpu-concat.summary.json

# fp16 conversion (needs onnx + onnxconverter-common)
uv run --no-project --with onnx --with onnxconverter-common -- python bench/to_fp16.py models/parakeet-v3-onnx-fp32 models/parakeet-v3-onnx-fp16

# one long recording: add --live for the live pass
apple/AppleBench/.build/release/apple-bench concat --tsv data/fleurs-nl/test.tsv \
  --audio-dir data/fleurs-nl/test --out results/concat-coreml.json --models models/fluidaudio
```
