# ADR 0002: UniFFI exports live in stt-core; stt-ffi only packages them

Status: accepted (December 2026)

## Decision
- `stt-core`'s public types carry `uniffi` derives behind its `uniffi` feature, and the `SttCore` object is in `stt_core::ffi`. The generated Swift module is therefore `stt_core`.
- `stt-ffi` is a packaging crate (`staticlib`/`cdylib`) that enables that feature and re-exports `stt_core`. Apps link `libstt_ffi.a` through `SttCoreFFI.xcframework`, built by `scripts/build-apple-core.sh`.
- `stt-core` itself stays a plain library, so Rust users and `stt-wasm` don't pay for UniFFI.

## Why not types defined in stt-ffi
Mirroring every type in a second crate doubles the data model and invites drift. UniFFI's library mode reads the metadata of dependency crates from the packaged dylib, so the split costs nothing.

## Linking next to FluidAudio (M1)
FluidAudio ships `libtext_processing_rs.a`, a Rust static library with its own copy of the Rust standard library. Linked next to `libstt_ffi.a`, the app failed with duplicate symbols (`_rust_eh_personality`).
`scripts/build-apple-core.sh` therefore prelinks each slice into a single object (`ld -r -all_load`) that exports only `_uniffi_*` and `_ffi_stt_core_*`. That object is then wrapped back into a static library (`libtool -static`). Our Rust std stays private, and any number of other Rust libraries can sit next to it.
