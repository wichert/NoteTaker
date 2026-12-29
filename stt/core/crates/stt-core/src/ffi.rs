//! UniFFI surface (Swift, Kotlin). Same calls as the Rust API.

use crate::corrections::{Edit, Proposal};
use crate::glossary::{FoundTerm, GlossarySearch, TermVerdict};
use crate::language::SpokenLanguage;
use crate::suggestions::{LlmAnswer, LlmJob, Suggestion, SuggestionKind, SuggestionVerdict};
use crate::vocabulary::{Term, VocabularyTerm};
use crate::wordlist_search::{WordListSearch, WordListSearchTerm};
use crate::{
    AsrResult, Checkpoint, Core, CoreConfig, CoreError, ExportFormat, JournalState, MergeSide,
    Output, Paragraph, ScoreJob, Segment, SequenceScores, SpeakerTurn, Transcript,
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

    /// Replaces the word list for final results handled from now on (see
    /// `Core::set_vocabulary`).
    pub fn set_vocabulary(&self, terms: Vec<Term>) {
        self.0.lock().unwrap().set_vocabulary(terms)
    }

    /// The word-list terms in use now, with the first segment each applied to.
    pub fn vocabulary(&self) -> Vec<VocabularyTerm> {
        self.0.lock().unwrap().vocabulary()
    }

    pub fn finish(&self) -> Vec<Output> {
        self.0.lock().unwrap().finish()
    }

    pub fn transcript(&self) -> Transcript {
        self.0.lock().unwrap().transcript()
    }
}

/// At most this many word-list candidates are scored per utterance; a scoring job with this many
/// was capped.
#[uniffi::export]
pub fn word_list_max_candidates() -> u32 {
    crate::vocabulary::MAX_CANDIDATES as u32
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

/// Gives `count` words from word `first` to `speaker`, or to a new speaker (`None`), splitting
/// sentences where needed. Unchanged for a range outside the transcript.
#[uniffi::export]
pub fn transcript_give_words(
    mut transcript: Transcript,
    first: u32,
    count: u32,
    speaker: Option<u32>,
) -> Transcript {
    transcript.give_words(first as usize, count as usize, speaker);
    transcript
}

/// Puts the changes `mine` and `theirs` made to `base` together (see `Transcript::merge`).
#[uniffi::export]
pub fn transcript_merge(
    base: Transcript,
    mine: Transcript,
    theirs: Transcript,
    prefer: MergeSide,
) -> Transcript {
    Transcript::merge(&base, &mine, &theirs, prefer)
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

/// One fix and the other places it may apply to (see `corrections.rs`).
#[derive(uniffi::Object)]
pub struct SttCorrection(Mutex<crate::corrections::Correction>);

#[uniffi::export]
impl SttCorrection {
    /// `pieces` are the ASR model's token pieces (as for `SttCore::set_token_pieces`);
    /// `boost` is the word-list boost (`CoreConfig::vocabulary_boost`); `language` the language
    /// spoken (its sound key).
    #[uniffi::constructor]
    pub fn new(
        transcript: Transcript,
        edit: Edit,
        pieces: Vec<String>,
        boost: f32,
        language: SpokenLanguage,
    ) -> Arc<Self> {
        let pieces = crate::vocabulary::Pieces::new(&pieces);
        Arc::new(SttCorrection(Mutex::new(
            crate::corrections::Correction::new(transcript, &edit, &pieces, boost, language),
        )))
    }

    pub fn jobs(&self) -> Vec<ScoreJob> {
        self.0.lock().unwrap().jobs()
    }

    pub fn submit_scores(&self, job_id: u64, scores: Vec<Vec<SequenceScores>>) {
        self.0.lock().unwrap().submit_scores(job_id, &scores)
    }

    pub fn proposals(&self) -> Vec<Proposal> {
        self.0.lock().unwrap().proposals()
    }

    pub fn apply(&self, accepted: Vec<u32>) -> Transcript {
        self.0.lock().unwrap().apply(&accepted)
    }
}

/// A search for suggestions in a transcript (see `suggestions.rs`): answer `llm_jobs` until
/// there are none, then `score_jobs`, then take `result`.
#[derive(uniffi::Object)]
pub struct SttSuggestionSearch(Mutex<crate::suggestions::SuggestionSearch>);

#[uniffi::export]
impl SttSuggestionSearch {
    /// `terms` are the recording's word lists; `pieces` the ASR model's token pieces;
    /// `language` the language spoken.
    #[uniffi::constructor]
    pub fn new(
        transcript: Transcript,
        terms: Vec<Term>,
        pieces: Vec<String>,
        language: SpokenLanguage,
    ) -> Arc<Self> {
        let pieces = crate::vocabulary::Pieces::new(&pieces);
        Arc::new(SttSuggestionSearch(Mutex::new(
            crate::suggestions::SuggestionSearch::new(transcript, terms, pieces, language),
        )))
    }

    pub fn llm_jobs(&self) -> Vec<LlmJob> {
        self.0.lock().unwrap().llm_jobs()
    }

    pub fn submit_llm(&self, job_id: u64, answer: LlmAnswer) {
        self.0.lock().unwrap().submit_llm(job_id, answer)
    }

    pub fn score_jobs(&self) -> Vec<ScoreJob> {
        self.0.lock().unwrap().score_jobs()
    }

    pub fn submit_scores(&self, job_id: u64, scores: Vec<Vec<SequenceScores>>) {
        self.0.lock().unwrap().submit_scores(job_id, &scores)
    }

    pub fn verdicts(&self) -> Vec<SuggestionVerdict> {
        self.0.lock().unwrap().verdicts()
    }

    pub fn result(&self) -> Transcript {
        self.0.lock().unwrap().result()
    }
}

/// A search for a transcript's word-list words (see `wordlist_search.rs`): answer `jobs`, then
/// take `result`.
#[derive(uniffi::Object)]
pub struct SttWordListSearch(Mutex<WordListSearch>);

#[uniffi::export]
impl SttWordListSearch {
    /// `pieces` are the ASR model's token pieces; `boost` the word-list boost
    /// (`CoreConfig::vocabulary_boost`); `language` the language spoken (its sound key).
    #[uniffi::constructor]
    pub fn new(
        transcript: Transcript,
        terms: Vec<WordListSearchTerm>,
        pieces: Vec<String>,
        boost: f32,
        language: SpokenLanguage,
    ) -> Arc<Self> {
        let pieces = crate::vocabulary::Pieces::new(&pieces);
        Arc::new(SttWordListSearch(Mutex::new(WordListSearch::new(
            transcript, terms, &pieces, boost, language,
        ))))
    }

    pub fn jobs(&self) -> Vec<ScoreJob> {
        self.0.lock().unwrap().jobs()
    }

    pub fn submit_scores(&self, job_id: u64, scores: Vec<Vec<SequenceScores>>) {
        self.0.lock().unwrap().submit_scores(job_id, &scores)
    }

    pub fn verdicts(&self) -> Vec<SuggestionVerdict> {
        self.0.lock().unwrap().verdicts()
    }

    pub fn result(&self) -> Transcript {
        self.0.lock().unwrap().result()
    }
}

/// The names and terms in a document's text by the rules (`glossary.rs`), ranked and cut at
/// `glossary_max_terms()`. `pieces` are the ASR model's token pieces (empty: the pieces rule is
/// off).
#[uniffi::export]
pub fn glossary_terms_from_text(
    text: String,
    pieces: Vec<String>,
    language: SpokenLanguage,
) -> Vec<FoundTerm> {
    let pieces = crate::vocabulary::Pieces::new(&pieces);
    crate::glossary::terms_from_text(&text, &pieces, language)
}

/// Several documents' terms as one list, ranked and cut at `limit`.
#[uniffi::export]
pub fn glossary_merge(lists: Vec<Vec<FoundTerm>>, limit: u32) -> Vec<FoundTerm> {
    crate::glossary::merge_terms(&lists, limit as usize)
}

/// At most this many words from documents per recording.
#[uniffi::export]
pub fn glossary_max_terms() -> u32 {
    crate::glossary::MAX_DOCUMENT_TERMS as u32
}

/// The JSON schema of the language model's answer to a `LlmTask::Terms` job.
#[uniffi::export]
pub fn glossary_llm_schema() -> String {
    crate::glossary::GLOSSARY_SCHEMA.to_string()
}

/// A search for the names and terms in a document with the rules and the language model (see
/// `glossary.rs`): answer `llm_jobs` until there are none, then take `result`. Without a model,
/// `rules` is the answer.
#[derive(uniffi::Object)]
pub struct SttGlossarySearch(Mutex<GlossarySearch>);

#[uniffi::export]
impl SttGlossarySearch {
    /// `pieces` are the ASR model's token pieces; `language` the document's language.
    #[uniffi::constructor]
    pub fn new(text: String, pieces: Vec<String>, language: SpokenLanguage) -> Arc<Self> {
        let pieces = crate::vocabulary::Pieces::new(&pieces);
        Arc::new(SttGlossarySearch(Mutex::new(GlossarySearch::new(
            &text, pieces, language,
        ))))
    }

    pub fn rules(&self) -> Vec<FoundTerm> {
        self.0.lock().unwrap().rules()
    }

    pub fn llm_jobs(&self) -> Vec<LlmJob> {
        self.0.lock().unwrap().llm_jobs()
    }

    pub fn submit_llm(&self, job_id: u64, answer: LlmAnswer) {
        self.0.lock().unwrap().submit_llm(job_id, answer)
    }

    pub fn result(&self) -> Vec<FoundTerm> {
        self.0.lock().unwrap().result()
    }

    pub fn verdicts(&self) -> Vec<TermVerdict> {
        self.0.lock().unwrap().verdicts()
    }
}

/// Takes over every suggestion of `kind` that still applies
/// (`Transcript::accept_suggestions`).
#[uniffi::export]
pub fn transcript_accept_suggestions(
    mut transcript: Transcript,
    kind: SuggestionKind,
) -> Transcript {
    transcript.accept_suggestions(kind);
    transcript
}

/// For each text, whether it is written in the transcript (`Transcript::contains_terms`).
#[uniffi::export]
pub fn transcript_contains_terms(transcript: Transcript, texts: Vec<String>) -> Vec<bool> {
    transcript.contains_terms(&texts)
}

/// The suggestions that still apply (`Transcript::suggestions`).
#[uniffi::export]
pub fn transcript_suggestions(transcript: Transcript) -> Vec<Suggestion> {
    transcript.suggestions()
}

/// Takes suggestion `id` over (`Transcript::accept_suggestion`).
#[uniffi::export]
pub fn transcript_accept_suggestion(mut transcript: Transcript, id: u32) -> Transcript {
    transcript.accept_suggestion(id);
    transcript
}

/// Ignores suggestion `id` (`Transcript::dismiss_suggestion`).
#[uniffi::export]
pub fn transcript_dismiss_suggestion(mut transcript: Transcript, id: u32) -> Transcript {
    transcript.dismiss_suggestion(id);
    transcript
}

/// A suggestion is kept unless the audio favors what was written by more than this
/// (`suggestions::MIN_GAIN`).
#[uniffi::export]
pub fn suggestion_min_gain() -> f32 {
    crate::suggestions::MIN_GAIN
}

/// [`suggestion_min_gain`] for `language` (`suggestions::min_gain`).
#[uniffi::export]
pub fn suggestion_min_gain_for(language: SpokenLanguage) -> f32 {
    crate::suggestions::min_gain(language)
}

/// The JSON shape the language model answers in (`suggestions::LLM_SCHEMA`).
#[uniffi::export]
pub fn suggestion_llm_schema() -> String {
    crate::suggestions::LLM_SCHEMA.to_string()
}

/// A person's edit of words `first..first + count` (see `Transcript::edit_words`).
#[uniffi::export]
pub fn transcript_edit_words(
    mut transcript: Transcript,
    first: u32,
    count: u32,
    text: String,
) -> Transcript {
    transcript.edit_words(first as usize, count as usize, &text);
    transcript
}

/// How far a fix may score below what was written elsewhere and still be proposed
/// (`corrections::BOOST`).
#[uniffi::export]
pub fn correction_boost() -> f32 {
    crate::corrections::BOOST
}

/// Whether fixing `wrong` to `right` changes more than punctuation (`corrections::changes_words`).
#[uniffi::export]
pub fn correction_changes_words(wrong: String, right: String) -> bool {
    crate::corrections::changes_words(&wrong, &right)
}
