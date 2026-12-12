//! UniFFI surface (Swift, Kotlin). Same calls as the Rust API.

use crate::{AsrResult, Core, CoreConfig, Output};
use std::sync::{Arc, Mutex};

#[derive(uniffi::Object)]
pub struct SttCore(Mutex<Core>);

#[uniffi::export]
impl SttCore {
    #[uniffi::constructor]
    pub fn new(config: CoreConfig) -> Arc<Self> {
        Arc::new(SttCore(Mutex::new(Core::new(config))))
    }

    pub fn push_audio(&self, samples: Vec<f32>) -> Vec<Output> {
        self.0.lock().unwrap().push_audio(&samples)
    }

    pub fn submit_asr(&self, job_id: u64, result: AsrResult) -> Vec<Output> {
        self.0.lock().unwrap().submit_asr(job_id, result)
    }

    pub fn finish(&self) -> Vec<Output> {
        self.0.lock().unwrap().finish()
    }
}

#[uniffi::export]
pub fn default_config() -> CoreConfig {
    CoreConfig::default()
}

#[uniffi::export]
pub fn synthetic_audio(seconds: u32, seed: u64) -> Vec<f32> {
    crate::synth::synthetic_audio(seconds, seed)
}

#[uniffi::export]
pub fn fake_asr(num_samples: u64) -> AsrResult {
    crate::synth::fake_asr(num_samples)
}
