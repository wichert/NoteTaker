# Note Taker (Notulist)

On-device speech-to-text for Dutch meetings and interviews: record or import audio, get a transcript with speakers and timestamps, fix mistakes once and have them fixed everywhere. Everything is transcribed on the device.

This monorepo holds the speech-to-text library and the apps built on it. The **macOS app** ships; the **iPhone and iPad app** is under way (ADR 0011); the web follows.

| Path | What |
|---|---|
| `stt/core/` | The STT core in Rust: a sans-IO pipeline that runs unchanged on every platform (Cargo workspace). |
| `stt/apple/SttKit/` | Swift package for macOS and iOS: Rust core bindings, engines (Parakeet on Core ML via FluidAudio), session host. |
| `apps/apple/` | `NoteTaker.xcodeproj` (`NoteTaker-macOS`, and `NoteTaker-iOS` for iPhone and iPad with its Live Activity extension `NoteTaker-iOSActivity`) and the shared SwiftUI package `NoteTakerUI` (with `RecordingActivity`, the Live Activity's library). |
| `eval/` | Accuracy and speed evaluation: WER scorer, FLEURS fetch script, our recordings (local only). |
| `docs/` | Research and design, spike report, ADRs, UI mockups. |
| `research/spike/` | The original spike (code and results), for reference. |

## Getting started

Requirements: macOS 27, Xcode 27 with the iOS platform (`xcodebuild -downloadPlatform iOS`), Rust via rustup with the iOS targets (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`).

```sh
make apple-core      # build the Rust core into SttCoreFFI.xcframework + Swift bindings (needed once, and after core changes)
open apps/apple/NoteTaker.xcodeproj
make test            # Rust, Swift package and app tests, on the Mac and an iPhone simulator
make ios-run         # the iOS app in the simulator (make app-run: the Mac app)
```

The app downloads its speech models on first use (about 0.5 GB) and keeps them in `~/Library/Application Support/Note Taker/Models` (on iOS, in the app's own Application Support).

## Design in one paragraph

The Rust core (`stt-core`) never touches devices, files, models or threads. The host app feeds it 16 kHz audio and gets back events (segments, sentences, words with timestamps) plus *work items* such as "transcribe samples 1.2 s–9.8 s". The host runs each work item on the best engine for its platform (Core ML on Apple, WebGPU in the browser, ONNX Runtime elsewhere) and hands the result back. So behaviour is identical everywhere while inference stays native. See `docs/research-and-design.md` and `docs/adr/`.

## Licenses

Parakeet TDT 0.6B v3 (NVIDIA) is CC-BY-4.0. FluidAudio is Apache-2.0.
