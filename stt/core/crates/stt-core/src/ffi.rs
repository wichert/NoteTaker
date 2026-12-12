//! UniFFI surface (Swift, Kotlin). Same calls as the Rust API.

use crate::{AsrResult, Core, CoreConfig, CoreError, ExportFormat, Output, Paragraph, Transcript};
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

    pub fn submit_vad(&self, job_id: u64, probabilities: Vec<f32>) -> Vec<Output> {
        self.0.lock().unwrap().submit_vad(job_id, probabilities)
    }

    pub fn submit_asr(&self, job_id: u64, result: AsrResult) -> Vec<Output> {
        self.0.lock().unwrap().submit_asr(job_id, result)
    }

    pub fn finish(&self) -> Vec<Output> {
        self.0.lock().unwrap().finish()
    }

    pub fn transcript(&self) -> Transcript {
        self.0.lock().unwrap().transcript()
    }
}

#[uniffi::export]
pub fn default_config() -> CoreConfig {
    CoreConfig::default()
}

/// Settings for transcribing a finished file.
#[uniffi::export]
pub fn import_config() -> CoreConfig {
    CoreConfig::import()
}

#[uniffi::export]
pub fn transcript_to_json(transcript: Transcript) -> String {
    transcript.to_json()
}

#[uniffi::export]
pub fn transcript_from_json(json: String) -> Result<Transcript, CoreError> {
    Transcript::from_json(&json)
}

#[uniffi::export]
pub fn empty_transcript(duration: f64) -> Transcript {
    Transcript::empty(duration)
}

#[uniffi::export]
pub fn transcript_paragraphs(transcript: Transcript) -> Vec<Paragraph> {
    transcript.paragraphs()
}

#[uniffi::export]
pub fn transcript_word_count(transcript: Transcript) -> u64 {
    transcript.word_count()
}

#[uniffi::export]
pub fn export_transcript(transcript: Transcript, format: ExportFormat, title: String) -> String {
    crate::export(&transcript, format, &title)
}

#[uniffi::export]
pub fn export_file_extension(format: ExportFormat) -> String {
    format.file_extension().to_string()
}

#[uniffi::export]
pub fn synthetic_audio(seconds: u32, seed: u64) -> Vec<f32> {
    crate::synth::synthetic_audio(seconds, seed)
}

#[uniffi::export]
pub fn fake_asr(num_samples: u64) -> AsrResult {
    crate::synth::fake_asr(num_samples)
}
