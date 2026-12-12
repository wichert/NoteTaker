# Note Taker monorepo

- The STT core is `stt/core` (Rust, sans-IO). Apps never get core logic; they host engines and UI.
- After changing anything in `stt/core`, run `make apple-core` before building Swift code: SttKit links `SttCoreFFI.xcframework` and the generated `Sources/SttCoreBindings/stt_core.swift`, both git-ignored build outputs.
- Tests: `make test-core`, `make test-apple`, `make app-test` (or `make test` for all). CI (`.github/workflows/ci.yml`) runs the same plus `cargo fmt --check` and `cargo clippy -D warnings`.
- Cross-host parity: `stt-core`'s `synthetic_round_trip_reference` test (88 segments, 907 words) is asserted by SttKit's and the app's tests too. If the core changes those numbers on purpose, update all three.
- UI copy is Dutch first (String Catalogs, source language `nl`), English second. No technical terms in the UI (see `docs/design/mockups.html`).
- `apps/apple/NoteTaker.xcodeproj` is checked in. Keep code in the Swift packages so the project file stays small.
- UniFFI: generate with `--no-format` (the formatter step hangs).
