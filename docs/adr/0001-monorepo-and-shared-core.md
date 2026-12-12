# ADR 0001: One monorepo, a shared sans-IO Rust core, native engines per platform

Status: accepted (December 2026)

## Context
Note Taker ships on macOS first, then iOS and the web, possibly other platforms later. Requirements and research: `docs/research-and-design.md`.

## Decision
- One monorepo: the STT library (`stt/`) and the apps (`apps/`).
- All pipeline logic (segmentation, transcript revisions, speakers, vocabulary, correction search, LLM prompt/validation) lives in `stt-core`, a sans-IO Rust state machine that emits work items.
- Inference stays native: Core ML through FluidAudio on Apple, onnxruntime-web/WebGPU in the browser, ONNX Runtime (parakeet-rs) elsewhere.
- Bindings: UniFFI for Swift (and later Kotlin), wasm-bindgen for the web.

## Evidence (spike, `docs/spike-report.md`)
- Identical segments and words from Rust, Swift, Node and the browser; core cost 0.07–0.78 s per hour of audio.
- Parakeet v3 Dutch FLEURS WER through the core: 7.56% (Core ML), 7.51% (browser WebGPU fp16).

## Consequences
- The team needs Rust and Swift (and TypeScript for web) skills, and the binding pipelines.
- Engines differ per platform; the golden corpus and the cross-host reference test keep them honest.
