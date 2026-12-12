//! The library that apps link. All UniFFI exports live in `stt_core::ffi` (behind its `uniffi`
//! feature), so the generated Swift module is `stt_core`; this crate only packages them.
pub use stt_core::*;
