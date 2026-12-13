//! UniFFI surface (Swift, Kotlin). Same calls as the Rust API.

use crate::{
    AsrResult, Checkpoint, Core, CoreConfig, CoreError, ExportFormat, JournalState, Output,
    Paragraph, Segment, SequenceScores, SpeakerTurn, Transcript,
};
use std::sync::{Arc, Mutex};

#[derive(uniffi::Object)]
pub struct SttCore(Mutex<Core>);

#[uniffi::export]
impl SttCore {
    #[uniffi::constructor]
    pub fn new(config: CoreConfig) -> Arc<Self> {
        Arc::new(SttCore(Mutex::new(Core::new(config))))
    }

    /// Continues from a stored checkpoint with the segments that were final by then.
    #[uniffi::constructor]
    pub fn resume(config: CoreConfig, checkpoint: Checkpoint, segments: Vec<Segment>) -> Arc<Self> {
        Arc::new(SttCore(Mutex::new(Core::resume(
            config,
            &checkpoint,
            segments,
        ))))
    }

    pub fn cancel_live(&self, job_id: u64) -> bool {
        self.0.lock().unwrap().cancel_live(job_id)
    }

    pub fn checkpoint(&self) -> Checkpoint {
        self.0.lock().unwrap().checkpoint()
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

    pub fn submit_embedding(&self, job_id: u64, embeddings: Vec<Vec<f32>>) -> Vec<Output> {
        self.0.lock().unwrap().submit_embedding(job_id, embeddings)
    }

    pub fn submit_diarization(&self, job_id: u64, turns: Vec<SpeakerTurn>) -> Vec<Output> {
        self.0.lock().unwrap().submit_diarization(job_id, turns)
    }

    pub fn submit_scores(&self, job_id: u64, scores: Vec<Vec<SequenceScores>>) -> Vec<Output> {
        self.0.lock().unwrap().submit_scores(job_id, scores)
    }

    /// The ASR model's token pieces (see `Core::set_token_pieces`).
    pub fn set_token_pieces(&self, pieces: Vec<String>) {
        self.0.lock().unwrap().set_token_pieces(pieces)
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

/// Settings for a recording in progress (live text, then the final pass).
#[uniffi::export]
pub fn live_config() -> CoreConfig {
    CoreConfig::live()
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
pub fn export_transcript(
    transcript: Transcript,
    format: ExportFormat,
    title: String,
    speaker_label: String,
) -> String {
    crate::export(&transcript, format, &title, &speaker_label)
}

/// The name shown for speaker `id`: the user's, or `fallback` ("Spreker {}") with the number.
#[uniffi::export]
pub fn transcript_speaker_label(transcript: Transcript, id: u32, fallback: String) -> String {
    transcript.speaker_label(id, &fallback)
}

#[uniffi::export]
pub fn transcript_rename_speaker(mut transcript: Transcript, id: u32, name: String) -> Transcript {
    transcript.rename_speaker(id, &name);
    transcript
}

/// Another speaker already called `name`, if any.
#[uniffi::export]
pub fn transcript_speaker_named(transcript: Transcript, name: String, except: u32) -> Option<u32> {
    transcript.speaker_named(&name, except)
}

#[uniffi::export]
pub fn transcript_merge_speakers(mut transcript: Transcript, from: u32, into: u32) -> Transcript {
    transcript.merge_speakers(from, into);
    transcript
}

#[uniffi::export]
pub fn transcript_new_speaker_id(transcript: Transcript) -> u32 {
    transcript.new_speaker_id()
}

/// Gives the sentences starting in `[start, end]` (a paragraph) to `speaker`.
#[uniffi::export]
pub fn transcript_set_speaker(
    mut transcript: Transcript,
    start: f64,
    end: f64,
    speaker: u32,
) -> Transcript {
    transcript.set_speaker(start, end, speaker);
    transcript
}

#[uniffi::export]
pub fn export_file_extension(format: ExportFormat) -> String {
    format.file_extension().to_string()
}

#[uniffi::export]
pub fn synthetic_audio(seconds: u32, seed: u64) -> Vec<f32> {
    crate::synth::synthetic_audio(seconds, seed)
}

/// Synthetic audio with `speakers` voices, and the true turns.
#[uniffi::export]
pub fn synthetic_conversation(seconds: u32, seed: u64, speakers: u32) -> SyntheticConversation {
    let (audio, turns) = crate::synth::synthetic_conversation(seconds, seed, speakers);
    SyntheticConversation { audio, turns }
}

#[derive(uniffi::Record)]
pub struct SyntheticConversation {
    pub audio: Vec<f32>,
    pub turns: Vec<SpeakerTurn>,
}

#[uniffi::export]
pub fn fake_embedding(samples: Vec<f32>) -> Vec<f32> {
    crate::synth::fake_embedding(&samples)
}

#[uniffi::export]
pub fn fake_diarization(samples: Vec<f32>) -> Vec<SpeakerTurn> {
    crate::synth::fake_diarization(&samples)
}

#[uniffi::export]
pub fn fake_asr(num_samples: u64) -> AsrResult {
    crate::synth::fake_asr(num_samples)
}

/// Token pieces for [`fake_asr`]'s words, for word-list tests.
#[uniffi::export]
pub fn fake_pieces() -> Vec<String> {
    crate::synth::fake_pieces()
}

/// A stand-in for scoring a word-list candidate: the term wins unless `prefer_written`.
#[uniffi::export]
pub fn fake_scores(candidate: crate::ScoreCandidate, prefer_written: bool) -> Vec<SequenceScores> {
    crate::synth::fake_scores(&candidate, prefer_written)
}

/// A journal line for a segment that just became final (see `read_journal`).
#[uniffi::export]
pub fn journal_segment_line(segment: Segment) -> String {
    crate::journal_segment_line(&segment)
}

/// A journal line for the core's latest checkpoint.
#[uniffi::export]
pub fn journal_checkpoint_line(checkpoint: Checkpoint) -> String {
    crate::journal_checkpoint_line(&checkpoint)
}

/// What a recording's journal holds after a crash: the checkpoint and the final segments.
#[uniffi::export]
pub fn read_journal(text: String) -> JournalState {
    crate::read_journal(&text)
}
