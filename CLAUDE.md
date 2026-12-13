# Note Taker monorepo

- The STT core is `stt/core` (Rust, sans-IO). Apps never get core logic; they host engines and UI.
- After changing anything in `stt/core`, run `make apple-core` before building Swift code: SttKit links `SttCoreFFI.xcframework` and the generated `Sources/SttCoreBindings/stt_core.swift`, both git-ignored build outputs.
- Tests: `make test-core`, `make test-apple`, `make app-test` (or `make test` for all). CI (`.github/workflows/ci.yml`) runs the same plus `cargo fmt --check` and `cargo clippy -D warnings`.
- Cross-host parity: `stt-core`'s `synthetic_round_trip_reference` test (88 segments, 907 words) is asserted by SttKit's and the app's tests too. If the core changes those numbers on purpose, update all three.
- UI copy is Dutch first (String Catalogs, source language `nl`), English second. No technical terms in the UI (see `docs/design/mockups.html`).
- `apps/apple/NoteTaker.xcodeproj` is checked in. Keep code in the Swift packages so the project file stays small.
- UniFFI: generate with `--no-format` (the formatter step hangs).
- `libstt_ffi.a` is prelinked so it exports only the UniFFI symbols (ADR 0002). Without that, it clashes with FluidAudio's Rust library at link time.
- The core asks the host for work: `RunVad` (speech probabilities per frame) and `RunAsr`. File import uses `CoreConfig::import()` (VAD segmentation); `Energy` stays the default, for tests and the parity reference.
- Accuracy and speed of the app's pipeline: `apps/apple/Tools/apple-eval` (see `eval/README.md`). Its `live` and `resume` modes are the recording soak and crash tests.
- Recording (ADR 0004): `LiveRecording` appends to `audio-16k.f32`, journals final segments and checkpoints to `journal.jsonl`, and encodes `audio.m4a` at the end. A recording left in state `recording` was interrupted; `Core::resume` continues from the journal. Keep `Core::checkpoint` and `resume` exact: `resume_from_checkpoint_matches_an_uninterrupted_run` guards it.
- Speakers (ADR 0005): the core asks for `RunEmbedding` (live labels, clustered in `speakers.rs`) and one `RunDiarization` at the end (FluidAudio offline VBx). Both are off by default so the parity reference stays; `import()` and `live()` turn them on. `resume_with_speakers_matches_an_uninterrupted_run` guards resume with live labels. Measure with `apple-eval diarize` and `eval/der.py`.
- Word lists (ADR 0003, M4 section): for a final utterance with a word list, the core finds candidate spans (`vocabulary.rs`) and asks the host for `RunScoring` (transducer rescoring with the Parakeet decoder and joint, `ParakeetScorer`). Spelling fixes and alternatives need no scores. The core needs the model's pieces (`set_token_pieces`). An empty list is today's pipeline; `resume_with_a_word_list_matches_an_uninterrupted_run` guards resume. Measure with `apple-eval … --vocabulary FILE` and `eval/vocab.py hits`.
