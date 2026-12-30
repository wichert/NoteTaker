//! Sans-IO speech-to-text pipeline core.
//!
//! The core owns no threads, no clock, no files and no models. The host:
//! 1. feeds 16 kHz mono audio with [`Core::push_audio`],
//! 2. runs every work item on its own engines, slicing the requested sample range from its
//!    own recording store: [`Output::RunVad`] on a voice activity detector (answered with
//!    [`Core::submit_vad`]) and [`Output::RunAsr`] on a speech recognizer ([`Core::submit_asr`]),
//!    With speakers on, also [`Output::RunEmbedding`] (voice embeddings for live labels, answered
//!    with [`Core::submit_embedding`]) and, once all audio is in, [`Output::RunDiarization`] (who
//!    speaks when in the whole recording, answered with [`Core::submit_diarization`]),
//!    With a word list ([`CoreConfig::vocabulary`], changed midway with
//!    [`Core::set_vocabulary`]), also [`Output::RunScoring`] (how well the
//!    ASR model fits given token sequences to stretches of audio, answered with
//!    [`Core::submit_scores`]),
//! 3. shows the [`Output::SegmentUpdated`] / [`Output::SegmentFinalized`] events, or reads the
//!    whole [`Transcript`] with [`Core::transcript`].
//!
//! Utterances come from the host's voice activity detector ([`Segmenter::Vad`]), or from a
//! built-in energy detector ([`Segmenter::Energy`]) that needs no engine, for tests.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};

#[cfg(feature = "uniffi")]
uniffi::setup_scaffolding!();

pub mod corrections;
pub mod export;
#[cfg(feature = "uniffi")]
mod ffi;
pub mod glossary;
mod journal;
pub mod language;
mod links;
pub mod merge;
pub mod speakers;
pub mod suggestions;
pub mod synth;
pub mod text;
mod transcript;
pub mod vocabulary;
pub mod wordlist_search;

pub use export::{export, ExportFormat};
pub use journal::{journal_checkpoint_line, journal_segment_line, read_journal, JournalState};
pub use language::SpokenLanguage;
pub use merge::MergeSide;
pub use speakers::{Speaker, SpeakerCentroid, SpeakerTurn};
pub use transcript::{
    CoreError, Paragraph, Transcript, TRANSCRIPT_SCHEMA_VERSION, TRANSCRIPT_SCHEMA_WRITTEN,
};
pub use vocabulary::{ScoreCandidate, SequenceScores, Term, VocabularyTerm};

/// Sample rate of all audio the core sees.
pub const SAMPLE_RATE: u32 = 16_000;

fn ms_to_samples(ms: u32) -> u64 {
    ms as u64 * SAMPLE_RATE as u64 / 1000
}

fn samples_to_secs(s: u64) -> f64 {
    s as f64 / SAMPLE_RATE as f64
}

/// Where utterance boundaries come from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum Segmenter {
    /// Built-in energy detector. Needs no engine; for tests and synthetic audio.
    Energy,
    /// The host's voice activity detector (Silero), asked for with [`Output::RunVad`].
    Vad,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
#[serde(default)]
pub struct CoreConfig {
    pub segmenter: Segmenter,
    /// Energy analysis frame length in samples (480 = 30 ms). With [`Segmenter::Vad`] it is
    /// the resolution for choosing cut points inside a VAD frame.
    pub frame_samples: u32,
    /// Absolute RMS below which a frame is never speech.
    pub min_rms: f32,
    /// A frame is speech when its RMS exceeds the noise floor times this ratio.
    pub speech_ratio: f32,
    /// Samples per VAD probability (4096 = 256 ms, Silero's chunk on Core ML).
    pub vad_frame_samples: u32,
    /// A VAD frame starts speech at or above this probability...
    pub vad_threshold: f32,
    /// ...and, inside an utterance, still counts as speech at or above this one.
    pub vad_neg_threshold: f32,
    /// Silence that closes an utterance.
    pub min_silence_ms: u32,
    /// Utterances with less speech than this are dropped.
    pub min_speech_ms: u32,
    /// Utterances are cut at the quietest frame of their last seconds beyond this length.
    pub max_utterance_ms: u32,
    pub pre_roll_ms: u32,
    pub post_roll_ms: u32,
    /// Audio before the utterance that the final pass also gets, for language context.
    /// Words that fall in this context are dropped from the result.
    pub left_context_ms: u32,
    /// How often to request a live (volatile) transcription of the open utterance. 0 disables pass 1.
    /// A new one is only requested once the previous one is answered, so a slow engine skips
    /// updates instead of falling behind.
    pub live_interval_ms: u32,
    /// The live pass transcribes at most this much of the end of the open utterance; earlier words
    /// keep their previous live text. Bounds the cost of a live pass on long utterances.
    pub live_window_ms: u32,
    /// Terms passed along with every ASR work item, for engines that take hotwords themselves.
    pub hotwords: Vec<String>,
    /// The user's word list: terms written where the final pass heard something like them.
    /// Needs the model's token pieces ([`Core::set_token_pieces`]) for anything but spelling.
    pub vocabulary: Vec<Term>,
    /// How much worse than the written words (log-probability) a term may score and still
    /// replace them. Higher writes terms more often, also where they were not said.
    pub vocabulary_boost: f32,
    /// Ask the host who speaks when ([`Output::RunDiarization`]) once all audio is in.
    pub speakers: bool,
    /// Label speakers while recording: each final utterance's voice is matched against the
    /// voices so far ([`Output::RunEmbedding`]).
    pub live_speakers: bool,
    /// Length of the windows a final utterance is cut into for live labels.
    pub speaker_window_ms: u32,
    /// A window at least this long may start a new speaker; shorter ones join the closest voice.
    pub speaker_min_new_ms: u32,
    /// Cosine similarity a window needs to join a voice heard before. 0.25 suits FluidAudio's
    /// WeSpeaker embeddings (eval/README.md, "Speakers (M3)"): 0.3 and up split people into
    /// several labels, 0.2 merges different people.
    pub speaker_threshold: f32,
    /// The language spoken (ADR 0010). Steers the sound key, the suggestions' instructions and
    /// the rules for finding words in documents. It doesn't change the speech model.
    pub language: SpokenLanguage,
}

impl Default for CoreConfig {
    fn default() -> Self {
        CoreConfig {
            segmenter: Segmenter::Energy,
            frame_samples: 480,
            min_rms: 0.0005,
            speech_ratio: 3.0,
            vad_frame_samples: 4096,
            vad_threshold: 0.5,
            vad_neg_threshold: 0.35,
            min_silence_ms: 600,
            min_speech_ms: 250,
            max_utterance_ms: 25_000,
            pre_roll_ms: 200,
            post_roll_ms: 400,
            left_context_ms: 4_000,
            live_interval_ms: 2_000,
            live_window_ms: 6_000,
            hotwords: Vec::new(),
            vocabulary: Vec::new(),
            vocabulary_boost: 4.0,
            speakers: false,
            live_speakers: false,
            speaker_window_ms: 3_000,
            speaker_min_new_ms: 1_500,
            speaker_threshold: 0.25,
            language: SpokenLanguage::Nl,
        }
    }
}

impl CoreConfig {
    /// For transcribing a finished file: VAD segments, final pass only, then speakers.
    pub fn import() -> Self {
        CoreConfig {
            segmenter: Segmenter::Vad,
            live_interval_ms: 0,
            speakers: true,
            ..CoreConfig::default()
        }
    }

    /// For a recording in progress: VAD segments, live text while someone speaks, then the
    /// final pass and a live speaker label per utterance; speakers again at the end.
    pub fn live() -> Self {
        CoreConfig {
            segmenter: Segmenter::Vad,
            speakers: true,
            live_speakers: true,
            ..CoreConfig::default()
        }
    }
}

/// The first second of a capped live window is context: its words come from the previous
/// live result, which saw the audio before it.
const LIVE_OVERLAP_MS: u32 = 1_000;

/// Where a crashed or stopped session can pick up again: every segment that starts before
/// `resume_sample` is final, but for the one in `continued`. A new core made with
/// [`Core::resume`] continues from there, given the recording's audio from `resume_sample` on.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Checkpoint {
    pub resume_sample: u64,
    /// The id the next utterance gets; segments with lower ids are final.
    pub next_segment_id: u64,
    /// End of the utterance before `resume_sample`, for splitting context words.
    pub last_closed_end_sample: Option<u64>,
    /// The voices heard before `resume_sample`, for live speaker labels.
    #[serde(default)]
    pub speakers: Vec<SpeakerCentroid>,
    /// The word list and its changes (ADR 0010). None: the config's list, unchanged (older
    /// journals).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub vocabulary: Option<Vec<VocabularyTerm>>,
    /// The utterance `next_segment_id`, when it is the rest of a long one cut in the middle of
    /// speech: it is open at `resume_sample`. None otherwise (and in older journals).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub continued: Option<ContinuedUtterance>,
}

/// An utterance that began where a long one was cut (see [`Checkpoint::continued`]).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ContinuedUtterance {
    /// The cut: inside a frame, before the checkpoint's `resume_sample`.
    pub start_sample: u64,
    /// Where the cut was decided, up to 3 s later: all frames until there count as speech.
    pub speech_until_sample: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum Pass {
    /// Fast provisional transcription of an utterance that is still open.
    Live,
    /// Accurate transcription of a closed utterance.
    Final,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum SegmentStatus {
    Volatile,
    Final,
}

/// How the engine's tokens map to words.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum TokenKind {
    /// Every token is a whole word.
    Word,
    /// SentencePiece sub-words: a leading '▁' (or space) starts a new word.
    SentencePiece,
}

/// One engine token. Times are seconds relative to the start of the work item's audio.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Token {
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub confidence: f32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct AsrResult {
    pub kind: TokenKind,
    pub tokens: Vec<Token>,
}

/// A word with absolute times in seconds from the start of the recording.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Word {
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub confidence: f32,
    /// Written or accepted by a person ([`Transcript::edit_words`], [`corrections::Correction`]). Nothing
    /// automatic changes it again. Not stored when false, so older transcripts read the same.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    #[cfg_attr(feature = "uniffi", uniffi(default = false))]
    pub edited: bool,
}

/// The replay unit: seek to `start`, stop at `end`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Sentence {
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub words: Vec<Word>,
    /// Who says it (see [`Transcript::speakers`]); `None` until known.
    #[serde(default)]
    pub speaker: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Segment {
    pub id: u64,
    pub start: f64,
    pub end: f64,
    pub status: SegmentStatus,
    pub sentences: Vec<Sentence>,
}

/// Work item: transcribe `[context_start_sample, end_sample)` of the host's recording.
/// The segment itself is `[start_sample, end_sample)`; audio before it is context only.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct AsrJob {
    pub job_id: u64,
    pub segment_id: u64,
    pub pass: Pass,
    pub context_start_sample: u64,
    pub start_sample: u64,
    pub end_sample: u64,
    pub hotwords: Vec<String>,
}

/// A range of the host's recording, in samples.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SampleRange {
    pub start_sample: u64,
    pub end_sample: u64,
}

/// Work item: a voice embedding (any fixed length, the same model throughout) for each window
/// of a final utterance, answered with [`Core::submit_embedding`]. An empty vector means "no
/// voice found".
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct EmbedJob {
    pub job_id: u64,
    pub segment_id: u64,
    pub windows: Vec<SampleRange>,
}

/// Work item: who speaks when in `[0, end_sample)` of the host's recording, answered with
/// [`Core::submit_diarization`]. Asked once, when all audio is in.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct DiarizeJob {
    pub job_id: u64,
    pub end_sample: u64,
}

/// Work item: score token sequences against stretches of a final utterance's audio, answered
/// with [`Core::submit_scores`] (one list of [`SequenceScores`] per candidate). The host runs its
/// model once on `audio`, which holds every candidate with some audio around it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ScoreJob {
    pub job_id: u64,
    pub segment_id: u64,
    pub audio: SampleRange,
    pub candidates: Vec<ScoreCandidate>,
}

/// Work item: voice activity probabilities for `[start_sample, end_sample)`, one per
/// `frame_samples` (the last frame may be shorter). Jobs cover consecutive ranges and must be
/// run in order on one detector, so its state carries over.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct VadJob {
    pub job_id: u64,
    pub start_sample: u64,
    pub end_sample: u64,
    pub frame_samples: u32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(tag = "type")]
pub enum Output {
    RunVad {
        job: VadJob,
    },
    RunAsr {
        job: AsrJob,
    },
    RunEmbedding {
        job: EmbedJob,
    },
    RunDiarization {
        job: DiarizeJob,
    },
    RunScoring {
        job: ScoreJob,
    },
    SegmentUpdated {
        segment: Segment,
    },
    SegmentFinalized {
        segment: Segment,
    },
    /// A segment that was shown as volatile turned out to be too short to keep.
    SegmentRemoved {
        segment_id: u64,
    },
    /// The final speaker labels are in: read the whole [`Transcript`] again.
    SpeakersUpdated,
}

/// How an utterance that began at a cut in a long one can be resumed (for checkpoints).
#[derive(Clone, Copy)]
struct Cut {
    /// Start of the first whole frame after the cut.
    resume_at: u64,
    /// See [`ContinuedUtterance::speech_until_sample`].
    speech_until: u64,
}

struct OpenUtterance {
    id: u64,
    start: u64,
    cut: Option<Cut>,
    last_speech_end: u64,
    speech_samples: u64,
    last_live_at: u64,
    announced: bool,
    /// Every frame since `start`, for choosing a cut point.
    frames: Vec<CutCandidate>,
}

/// A frame of an open utterance, as a place to cut it when it grows too long.
#[derive(Clone, Copy)]
struct CutCandidate {
    start: u64,
    len: u64,
    /// Lower is quieter: the VAD probability, or the RMS for the energy segmenter.
    score: f32,
    /// RMS of the quietest point inside the frame (tie-break).
    rms: f32,
    /// Where to cut inside this frame.
    cut_at: u64,
}

/// One segmentation step: a frame with a speech decision.
struct Frame {
    start: u64,
    end: u64,
    speech: bool,
    score: f32,
    rms: f32,
    cut_at: u64,
}

/// A VAD frame waiting for its probability.
#[derive(Clone, Copy)]
struct VadWindow {
    start: u64,
    end: u64,
    /// Quietest energy sub-frame inside the window: (centre sample, rms).
    quiet_at: u64,
    quiet_rms: f32,
}

#[derive(Clone)]
struct PendingJob {
    segment_id: u64,
    /// End of the utterance before this one when the job was made (for checkpoints).
    prev_closed_end: Option<u64>,
    cut: Option<Cut>,
    pass: Pass,
    context_start_sample: u64,
    /// Words whose midpoint lies before this belong to the previous segment.
    keep_from_sample: u64,
    start_sample: u64,
    end_sample: u64,
}

/// A final utterance waiting for the scores of its word-list candidates. Its ASR job stays in
/// `Core::jobs` (under the scoring job's id) until then, so checkpoints and speakers wait too.
struct PendingScore {
    words: Vec<vocabulary::HypWord>,
    fixes: Vec<vocabulary::Fix>,
    /// The terms `find` saw: a later change of the word list leaves this utterance alone.
    terms: Vec<Term>,
}

/// A final utterance waiting for its live speaker label.
struct PendingEmbed {
    job_id: u64,
    segment: Segment,
    windows: Vec<(u64, u64)>,
    start_sample: u64,
    prev_closed_end: Option<u64>,
    cut: Option<Cut>,
    answer: Option<Vec<Vec<f32>>>,
}

#[derive(Clone, Copy, PartialEq)]
enum Diarization {
    NotAsked,
    Asked(u64),
    Done,
}

/// The sans-IO pipeline state machine.
pub struct Core {
    cfg: CoreConfig,
    /// Where this core's audio starts (a resumed one's checkpoint): its frames count from here.
    origin: u64,
    /// Samples segmented so far (frame aligned).
    pos: u64,
    /// Samples pushed so far.
    pushed: u64,
    carry: Vec<f32>,
    noise: f32,
    utt: Option<OpenUtterance>,
    next_segment: u64,
    next_job: u64,
    jobs: HashMap<u64, PendingJob>,
    finalized: HashSet<u64>,
    /// End of the last closed utterance (for splitting context words).
    last_closed_end: Option<u64>,
    /// VAD jobs in the order they were handed out, with their windows.
    vad_jobs: VecDeque<(u64, Vec<VadWindow>)>,
    /// VAD answers that arrived before an earlier job's answer.
    vad_answers: HashMap<u64, Vec<f32>>,
    /// Start of the next frame to hand to the VAD.
    vad_cursor: u64,
    /// `finish` was called; close the open utterance once all VAD answers are in.
    finishing: bool,
    segments: BTreeMap<u64, Segment>,
    /// Voices heard so far (live labels).
    voices: speakers::OnlineSpeakers,
    /// Final utterances waiting for their live label, by segment id; applied in that order.
    embeds: BTreeMap<u64, PendingEmbed>,
    diarization: Diarization,
    /// The diarization answer, kept until every final utterance is in.
    turns: Option<Vec<SpeakerTurn>>,
    /// The ASR model's token pieces, for the word list.
    pieces: vocabulary::Pieces,
    /// Final utterances waiting for scores, by scoring job id.
    scoring: HashMap<u64, PendingScore>,
    /// The word list and its changes (ADR 0010): each term with the segments it applies to, in
    /// the order the terms were added.
    history: Vec<VocabularyTerm>,
    /// [`Core::set_vocabulary`] changed the list (or a resumed checkpoint had a changed one).
    changed: bool,
    /// The highest segment id whose final result went through the word list. Not in the
    /// checkpoint: every segment below a checkpoint's `next_segment_id` is final.
    last_found: Option<u64>,
}

impl Core {
    pub fn new(cfg: CoreConfig) -> Self {
        let mut history: Vec<VocabularyTerm> = Vec::new();
        for term in cfg.vocabulary.iter().cloned().map(Term::normalized) {
            if !history.iter().any(|e| e.term == term) {
                history.push(VocabularyTerm {
                    term,
                    from_segment: 0,
                    until_segment: None,
                });
            }
        }
        Core {
            cfg,
            origin: 0,
            pos: 0,
            pushed: 0,
            carry: Vec::new(),
            noise: 0.0,
            utt: None,
            next_segment: 1,
            next_job: 1,
            jobs: HashMap::new(),
            finalized: HashSet::new(),
            last_closed_end: None,
            vad_jobs: VecDeque::new(),
            vad_answers: HashMap::new(),
            vad_cursor: 0,
            finishing: false,
            segments: BTreeMap::new(),
            voices: speakers::OnlineSpeakers::default(),
            embeds: BTreeMap::new(),
            diarization: Diarization::NotAsked,
            turns: None,
            pieces: vocabulary::Pieces::default(),
            scoring: HashMap::new(),
            history,
            changed: false,
            last_found: None,
        }
    }

    /// Continues a session from `checkpoint`, keeping `segments` that are final by then. Push the
    /// recording's audio from `checkpoint.resume_sample` on.
    pub fn resume(cfg: CoreConfig, checkpoint: &Checkpoint, segments: Vec<Segment>) -> Self {
        let mut core = Core::new(cfg);
        let at = checkpoint.resume_sample;
        core.origin = at;
        core.pos = at;
        core.pushed = at;
        core.vad_cursor = at;
        core.next_segment = checkpoint.next_segment_id.max(1);
        core.last_closed_end = checkpoint.last_closed_end_sample;
        core.voices.centroids = checkpoint.speakers.clone();
        if let Some(vocabulary) = &checkpoint.vocabulary {
            core.history = vocabulary.clone();
            core.changed = true;
        }
        core.last_found = checkpoint.next_segment_id.checked_sub(1);
        for segment in segments {
            if segment.id < core.next_segment && segment.status == SegmentStatus::Final {
                core.finalized.insert(segment.id);
                core.segments.insert(segment.id, segment);
            }
        }
        if let Some(c) = &checkpoint.continued {
            // Open, as right after the cut; `step` adds the frames up to `speech_until` again.
            core.utt = Some(OpenUtterance {
                id: core.next_segment,
                start: c.start_sample,
                cut: Some(Cut {
                    resume_at: at,
                    speech_until: c.speech_until_sample,
                }),
                last_speech_end: c.speech_until_sample,
                speech_samples: 0,
                last_live_at: c.speech_until_sample,
                announced: false,
                frames: Vec::new(),
            });
            core.next_segment += 1;
        }
        core
    }

    /// The latest point a new core could resume from (see [`Checkpoint`]). Moves forward each
    /// time an utterance is final.
    pub fn checkpoint(&self) -> Checkpoint {
        let earliest_final = self
            .jobs
            .values()
            .filter(|j| j.pass == Pass::Final)
            .map(|j| (j.start_sample, j.segment_id, j.prev_closed_end, j.cut))
            .chain(
                self.embeds
                    .iter()
                    .map(|(id, e)| (e.start_sample, *id, e.prev_closed_end, e.cut)),
            )
            .min_by_key(|j| j.0);
        let (at, next_segment_id, last_closed_end_sample, cut) = match (earliest_final, &self.utt) {
            (Some(job), _) => job,
            (None, Some(u)) => (u.start, u.id, self.last_closed_end, u.cut),
            (None, None) => (self.pos, self.next_segment, self.last_closed_end, None),
        };
        // On the segmenter's frame grid, so the resumed core sees the same frames. After a cut in
        // the middle of a long utterance that is the first whole frame, with the rest of the
        // utterance open; else the last one before `at`, unless that would reach back into the
        // previous utterance (the end of the audio, in a frame that is not whole).
        let fs = self.segment_frame_samples() as u64;
        let offset = self.origin % fs;
        let aligned = at.saturating_sub(offset) / fs * fs + offset;
        let resume_sample = match cut {
            Some(cut) => cut.resume_at,
            None if aligned <= at && last_closed_end_sample.is_none_or(|end| end <= aligned) => {
                aligned
            }
            None => at,
        };
        Checkpoint {
            resume_sample,
            next_segment_id,
            last_closed_end_sample,
            speakers: self.voices.centroids.clone(),
            // The whole history, closed entries too: it changes only with `set_vocabulary`, so
            // the host writes it once per change (ADR 0010 D39), and a resumed core has the same
            // history (`set_vocabulary` may reopen a closed entry).
            vocabulary: self.changed.then(|| self.history.clone()),
            continued: cut.map(|cut| ContinuedUtterance {
                start_sample: at,
                speech_until_sample: cut.speech_until,
            }),
        }
    }

    fn segment_frame_samples(&self) -> u32 {
        match self.cfg.segmenter {
            Segmenter::Energy => self.cfg.frame_samples,
            Segmenter::Vad => self.cfg.vad_frame_samples,
        }
    }

    pub fn config(&self) -> &CoreConfig {
        &self.cfg
    }

    /// The ASR model's token pieces: `pieces[id]` is the text of token `id`, a leading space or
    /// '▁' starting a word. Needed to score word-list terms; without them only other spellings
    /// of a term are fixed.
    pub fn set_token_pieces(&mut self, pieces: Vec<String>) {
        self.pieces = vocabulary::Pieces::new(&pieces);
    }

    /// Replaces the word list for final results handled from now on (ADR 0010 section 2): the
    /// first utterance whose final pass is not answered yet. Scoring already asked for keeps the
    /// old list. The same terms again (in any order, alternatives compared as a set) change
    /// nothing.
    pub fn set_vocabulary(&mut self, terms: Vec<Term>) {
        let mut wanted: Vec<Term> = Vec::new();
        for term in terms.into_iter().map(Term::normalized) {
            if !wanted.contains(&term) {
                wanted.push(term);
            }
        }
        let active: HashSet<&Term> = self
            .history
            .iter()
            .filter(|e| e.until_segment.is_none())
            .map(|e| &e.term)
            .collect();
        if active == wanted.iter().collect::<HashSet<&Term>>() {
            return;
        }
        let from = self.first_unhandled();
        for entry in &mut self.history {
            if entry.until_segment.is_none() && !wanted.contains(&entry.term) {
                entry.until_segment = Some(from);
            }
        }
        for term in wanted {
            if self
                .history
                .iter()
                .any(|e| e.until_segment.is_none() && e.term == term)
            {
                continue;
            }
            // Taken away and given back before any utterance used the change: as if it stayed.
            if let Some(entry) = self
                .history
                .iter_mut()
                .find(|e| e.term == term && e.until_segment == Some(from))
            {
                entry.until_segment = None;
                continue;
            }
            self.history.push(VocabularyTerm {
                term,
                from_segment: from,
                until_segment: None,
            });
        }
        // An entry closed where it starts never applied.
        self.history
            .retain(|e| e.until_segment != Some(e.from_segment));
        self.changed = true;
    }

    /// The word-list terms in use now, with the first segment each applied to.
    pub fn vocabulary(&self) -> Vec<VocabularyTerm> {
        self.history
            .iter()
            .filter(|e| e.until_segment.is_none())
            .cloned()
            .collect()
    }

    /// The first segment a word-list change applies to (ADR 0010 D5): every segment below it has
    /// been through the word list or is waiting for its scores, whatever order the host answered
    /// final passes in; every segment from it on has not.
    fn first_unhandled(&self) -> u64 {
        let lowest = self
            .jobs
            .iter()
            .filter(|(id, j)| j.pass == Pass::Final && !self.scoring.contains_key(id))
            .map(|(_, j)| j.segment_id)
            .chain(self.utt.as_ref().map(|u| u.id))
            .chain(std::iter::once(self.next_segment))
            .min()
            .unwrap_or(self.next_segment);
        lowest.max(self.last_found.map_or(0, |s| s + 1))
    }

    /// The word-list terms for segment `segment_id`, in the order they were added.
    fn terms_for(&self, segment_id: u64) -> Vec<Term> {
        self.history
            .iter()
            .filter(|e| {
                e.from_segment <= segment_id && e.until_segment.is_none_or(|u| segment_id < u)
            })
            .map(|e| e.term.clone())
            .collect()
    }

    /// Feed audio (16 kHz mono f32). Returns work items and events.
    pub fn push_audio(&mut self, samples: &[f32]) -> Vec<Output> {
        self.pushed += samples.len() as u64;
        let mut out = Vec::new();
        let fs = self.segment_frame_samples() as usize;
        let mut windows = Vec::new();
        let mut rest = samples;
        if !self.carry.is_empty() {
            let need = fs - self.carry.len();
            let take = need.min(rest.len());
            self.carry.extend_from_slice(&rest[..take]);
            rest = &rest[take..];
            if self.carry.len() == fs {
                let frame = std::mem::take(&mut self.carry);
                self.consume(&frame, &mut windows, &mut out);
            }
        }
        let mut chunks = rest.chunks_exact(fs);
        for frame in &mut chunks {
            self.consume(frame, &mut windows, &mut out);
        }
        self.carry.extend_from_slice(chunks.remainder());
        self.request_vad(windows, &mut out);
        out
    }

    /// End of input: close the open utterance (after the last VAD answers, if any are due).
    pub fn finish(&mut self) -> Vec<Output> {
        let mut out = Vec::new();
        self.finishing = true;
        if self.cfg.segmenter == Segmenter::Vad && !self.carry.is_empty() {
            let frame = std::mem::take(&mut self.carry);
            let mut windows = Vec::new();
            self.consume(&frame, &mut windows, &mut out);
            self.request_vad(windows, &mut out);
        }
        self.finish_if_done(&mut out);
        out
    }

    /// Hand back the voice activity probabilities for a [`VadJob`], one per frame.
    pub fn submit_vad(&mut self, job_id: u64, probabilities: Vec<f32>) -> Vec<Output> {
        let mut out = Vec::new();
        if !self.vad_jobs.iter().any(|(id, _)| *id == job_id) {
            return out;
        }
        self.vad_answers.insert(job_id, probabilities);
        while let Some(probs) = self
            .vad_jobs
            .front()
            .and_then(|(id, _)| self.vad_answers.remove(id))
        {
            let (_, windows) = self.vad_jobs.pop_front().expect("front exists");
            for (i, w) in windows.into_iter().enumerate() {
                // A missing probability (short answer) counts as silence.
                let p = probs.get(i).copied().unwrap_or(0.0);
                let speech = if self.utt.is_some() {
                    p >= self.cfg.vad_neg_threshold
                } else {
                    p >= self.cfg.vad_threshold
                };
                self.pos = w.end;
                self.step(
                    Frame {
                        start: w.start,
                        end: w.end,
                        speech,
                        score: p,
                        rms: w.quiet_rms,
                        cut_at: w.quiet_at,
                    },
                    &mut out,
                );
            }
        }
        self.finish_if_done(&mut out);
        out
    }

    /// Hand back the engine output for a work item.
    pub fn submit_asr(&mut self, job_id: u64, result: AsrResult) -> Vec<Output> {
        let Some(job) = self.jobs.remove(&job_id) else {
            return Vec::new();
        };
        if job.pass == Pass::Live && self.finalized.contains(&job.segment_id) {
            return Vec::new(); // stale live result
        }
        let offset = samples_to_secs(job.context_start_sample);
        let keep_from = samples_to_secs(job.keep_from_sample);
        let mut words: Vec<vocabulary::HypWord> = match result.kind {
            TokenKind::Word => text::word_token_words(&result.tokens),
            TokenKind::SentencePiece => text::sentencepiece_words(&result.tokens),
        }
        .into_iter()
        .map(|(word, tokens)| vocabulary::HypWord { word, tokens })
        .collect();
        for w in &mut words {
            w.word.start += offset;
            w.word.end += offset;
        }
        // Words in the left context belong to the previous segment.
        words.retain(|w| (w.word.start + w.word.end) / 2.0 >= keep_from);
        let terms = match job.pass {
            Pass::Final => {
                self.last_found = self.last_found.max(Some(job.segment_id));
                self.terms_for(job.segment_id)
            }
            Pass::Live => Vec::new(),
        };
        if !terms.is_empty() {
            let fixes = vocabulary::find(
                &terms,
                &self.pieces,
                &words,
                &result.tokens,
                job.end_sample,
                self.cfg.language,
            );
            let candidates: Vec<ScoreCandidate> = fixes
                .iter()
                .filter_map(|f| match f {
                    vocabulary::Fix::Score { candidate, .. } => Some(candidate.clone()),
                    vocabulary::Fix::Spelling { .. } => None,
                })
                .collect();
            if !candidates.is_empty() {
                let job_id = self.next_job;
                self.next_job += 1;
                let segment_id = job.segment_id;
                let audio = vocabulary::job_audio(&candidates, job.end_sample);
                self.finalized.insert(segment_id);
                self.jobs.insert(job_id, job);
                self.scoring.insert(
                    job_id,
                    PendingScore {
                        words,
                        fixes,
                        terms,
                    },
                );
                return vec![Output::RunScoring {
                    job: ScoreJob {
                        job_id,
                        segment_id,
                        audio,
                        candidates,
                    },
                }];
            }
            let words = self.apply_fixes(words, &fixes, &[], &terms);
            return self.complete(job, words);
        }
        let mut words: Vec<Word> = words.into_iter().map(|w| w.word).collect();
        if job.pass == Pass::Live && job.context_start_sample > job.start_sample {
            // A capped live window: the words before it come from the previous live result.
            if let Some(previous) = self.segments.get(&job.segment_id) {
                let mut earlier: Vec<Word> = previous
                    .sentences
                    .iter()
                    .flat_map(|s| s.words.iter().cloned())
                    .filter(|w| (w.start + w.end) / 2.0 < keep_from)
                    .collect();
                // No word twice where the two results meet.
                if let Some(seam) = earlier.last().map(|w| w.end) {
                    words.retain(|w| (w.start + w.end) / 2.0 >= seam);
                }
                earlier.append(&mut words);
                words = earlier;
            }
        }
        self.complete(job, words)
    }

    /// Builds the utterance from its words and hands it on: final (after its live speaker label
    /// when those are on) or live text.
    fn complete(&mut self, job: PendingJob, words: Vec<Word>) -> Vec<Output> {
        let segment = Segment {
            id: job.segment_id,
            start: samples_to_secs(job.start_sample),
            end: samples_to_secs(job.end_sample),
            status: match job.pass {
                Pass::Live => SegmentStatus::Volatile,
                Pass::Final => SegmentStatus::Final,
            },
            sentences: text::build_sentences(words),
        };
        self.segments.insert(segment.id, segment.clone());
        match job.pass {
            Pass::Final if self.cfg.live_speakers => {
                self.finalized.insert(job.segment_id);
                let windows = speakers::windows(
                    job.start_sample,
                    job.end_sample,
                    ms_to_samples(self.cfg.speaker_window_ms),
                );
                let job_id = self.next_job;
                self.next_job += 1;
                let mut out = vec![Output::RunEmbedding {
                    job: EmbedJob {
                        job_id,
                        segment_id: segment.id,
                        windows: windows
                            .iter()
                            .map(|&(start_sample, end_sample)| SampleRange {
                                start_sample,
                                end_sample,
                            })
                            .collect(),
                    },
                }];
                self.embeds.insert(
                    segment.id,
                    PendingEmbed {
                        job_id,
                        segment,
                        windows,
                        start_sample: job.start_sample,
                        prev_closed_end: job.prev_closed_end,
                        cut: job.cut,
                        answer: None,
                    },
                );
                self.apply_embeddings(&mut out);
                out
            }
            Pass::Final => {
                self.finalized.insert(job.segment_id);
                let mut out = vec![Output::SegmentFinalized { segment }];
                self.apply_embeddings(&mut out);
                out
            }
            Pass::Live => vec![Output::SegmentUpdated { segment }],
        }
    }

    /// Hand back the scores for a [`ScoreJob`]: per candidate, one [`SequenceScores`] per
    /// sequence. A candidate without a fitting answer keeps what was written.
    pub fn submit_scores(&mut self, job_id: u64, scores: Vec<Vec<SequenceScores>>) -> Vec<Output> {
        let (Some(pending), Some(job)) = (self.scoring.remove(&job_id), self.jobs.remove(&job_id))
        else {
            return Vec::new();
        };
        let words = self.apply_fixes(pending.words, &pending.fixes, &scores, &pending.terms);
        self.complete(job, words)
    }

    /// Writes word-list terms into an utterance's words: every other spelling, then the
    /// candidates whose term scored close enough to the written words (best first), where they
    /// do not overlap a change already made. `scores` answers the `Fix::Score` items in order.
    fn apply_fixes(
        &self,
        mut words: Vec<vocabulary::HypWord>,
        fixes: &[vocabulary::Fix],
        scores: &[Vec<SequenceScores>],
        terms: &[Term],
    ) -> Vec<Word> {
        let mut chosen: Vec<(std::ops::Range<usize>, usize, f32)> = Vec::new();
        let mut answers = scores.iter();
        let mut scored = Vec::new();
        for fix in fixes {
            match fix {
                vocabulary::Fix::Spelling { words, term } => {
                    chosen.push((words.clone(), *term, f32::INFINITY))
                }
                vocabulary::Fix::Score {
                    words,
                    term,
                    candidate,
                    strict,
                } => {
                    let gain = answers
                        .next()
                        .and_then(|answer| vocabulary::gain(candidate, answer));
                    // Another case only (a name that is also a word) needs half the boost.
                    let needed = if *strict {
                        -self.cfg.vocabulary_boost / 2.0
                    } else {
                        -self.cfg.vocabulary_boost
                    };
                    if let Some(gain) = gain.filter(|g| *g > needed) {
                        scored.push((words.clone(), *term, gain));
                    }
                }
            }
        }
        scored.sort_by(|a, b| b.2.total_cmp(&a.2));
        chosen.extend(scored);
        let mut taken: Vec<(std::ops::Range<usize>, usize)> = Vec::new();
        for (range, term, _) in chosen {
            if taken
                .iter()
                .all(|(r, _)| r.end <= range.start || range.end <= r.start)
            {
                taken.push((range, term));
            }
        }
        // From the end, so earlier ranges stay valid.
        taken.sort_by_key(|a| std::cmp::Reverse(a.0.start));
        for (range, term) in taken {
            vocabulary::replace(&mut words, range, &terms[term].text);
        }
        words.into_iter().map(|w| w.word).collect()
    }

    /// Hand back one voice embedding per window of an [`EmbedJob`].
    pub fn submit_embedding(&mut self, job_id: u64, embeddings: Vec<Vec<f32>>) -> Vec<Output> {
        let mut out = Vec::new();
        if let Some(e) = self.embeds.values_mut().find(|e| e.job_id == job_id) {
            e.answer = Some(embeddings);
            self.apply_embeddings(&mut out);
        }
        out
    }

    /// Hand back who speaks when for a [`DiarizeJob`]. Speaker numbers are the host's own.
    pub fn submit_diarization(&mut self, job_id: u64, turns: Vec<SpeakerTurn>) -> Vec<Output> {
        let mut out = Vec::new();
        if self.diarization == Diarization::Asked(job_id) {
            self.turns = Some(turns);
            self.apply_final_speakers(&mut out);
        }
        out
    }

    /// Labels final utterances in the order they were spoken, so the voices learnt so far never
    /// depend on how fast the host answered (and a checkpoint covers exactly the ones applied).
    fn apply_embeddings(&mut self, out: &mut Vec<Output>) {
        while let Some((&id, e)) = self.embeds.iter().next() {
            let earlier_final_pending = self
                .jobs
                .values()
                .any(|j| j.pass == Pass::Final && j.segment_id < id);
            if e.answer.is_none() || earlier_final_pending {
                break;
            }
            let e = self.embeds.remove(&id).expect("first exists");
            let segment = self.label_live(e);
            self.segments.insert(segment.id, segment.clone());
            out.push(Output::SegmentFinalized { segment });
        }
        self.apply_final_speakers(out);
    }

    fn label_live(&mut self, e: PendingEmbed) -> Segment {
        let answer = e.answer.unwrap_or_default();
        let min_new = ms_to_samples(self.cfg.speaker_min_new_ms);
        let fallback = self
            .segments
            .range(..e.segment.id)
            .rev()
            .flat_map(|(_, s)| s.sentences.iter().rev())
            .find_map(|s| s.speaker);
        let mut previous = fallback;
        let mut labels = Vec::new();
        for (i, &(start, end)) in e.windows.iter().enumerate() {
            let embedding = answer.get(i).map(Vec::as_slice).unwrap_or(&[]);
            let label = self
                .voices
                .assign(
                    embedding,
                    self.cfg.speaker_threshold,
                    end - start >= min_new,
                )
                .or(previous);
            labels.push(((samples_to_secs(start), samples_to_secs(end)), label));
            previous = label;
        }
        // A leading window without a voice takes the first one found.
        let first = labels.iter().find_map(|l| l.1);
        let label_at = |w: &Word| {
            let mid = (w.start + w.end) / 2.0;
            labels
                .iter()
                .find(|((s, e), _)| mid >= *s && mid < *e)
                .or(if mid < labels.first().map_or(0.0, |l| l.0 .0) {
                    labels.first()
                } else {
                    labels.last()
                })
                .and_then(|l| l.1)
                .or(first)
        };
        let words = e
            .segment
            .sentences
            .into_iter()
            .flat_map(|s| s.words)
            .collect();
        Segment {
            sentences: speakers::assign_words(text::build_sentences(words), label_at),
            ..e.segment
        }
    }

    /// Once all audio is in, asks the host for the final speakers...
    fn request_diarization(&mut self, out: &mut Vec<Output>) {
        if self.cfg.speakers && self.diarization == Diarization::NotAsked {
            let job_id = self.next_job;
            self.next_job += 1;
            self.diarization = Diarization::Asked(job_id);
            out.push(Output::RunDiarization {
                job: DiarizeJob {
                    job_id,
                    end_sample: self.pushed,
                },
            });
        }
    }

    /// ...and applies them once every utterance is final.
    fn apply_final_speakers(&mut self, out: &mut Vec<Output>) {
        let Diarization::Asked(_) = self.diarization else {
            return;
        };
        let all_final = !self.jobs.values().any(|j| j.pass == Pass::Final)
            && self.embeds.is_empty()
            && self.utt.is_none()
            && self.vad_jobs.is_empty();
        if !all_final {
            return;
        }
        let Some(turns) = self.turns.take() else {
            return;
        };
        self.diarization = Diarization::Done;
        if turns.is_empty() {
            return; // no voices found: keep the live labels
        }
        let live: Vec<(f64, f64, u32)> = self
            .segments
            .values()
            .flat_map(|s| &s.sentences)
            .filter_map(|s| s.speaker.map(|id| (s.start, s.end, id)))
            .collect();
        let map = speakers::match_labels(&turns, &live);
        let turns: Vec<SpeakerTurn> = turns
            .into_iter()
            .map(|t| SpeakerTurn {
                speaker: map[&t.speaker],
                ..t
            })
            .collect();
        for segment in self.segments.values_mut() {
            let words = std::mem::take(&mut segment.sentences)
                .into_iter()
                .flat_map(|s| s.words)
                .collect();
            segment.sentences = speakers::assign_words(text::build_sentences(words), |w| {
                speakers::speaker_at(&turns, w.start, w.end)
            });
        }
        // Number the speakers 1, 2, 3… in the order in which they first speak. Live labels the
        // final pass dropped would otherwise leave gaps ("Spreker 1, 4, 5"), and a speaker the
        // live labels missed would get a number out of order.
        let renumber = speakers::renumber(
            self.segments
                .values()
                .flat_map(|s| &s.sentences)
                .filter_map(|s| s.speaker.map(|id| (s.start, id))),
        );
        for sentence in self.segments.values_mut().flat_map(|s| &mut s.sentences) {
            sentence.speaker = sentence.speaker.map(|id| renumber[&id]);
        }
        out.push(Output::SpeakersUpdated);
    }

    /// Drops a live job the host will not run (it is behind, and the text would be stale). The
    /// core asks for a new live pass later. Final jobs cannot be dropped; returns whether it was.
    pub fn cancel_live(&mut self, job_id: u64) -> bool {
        if self.jobs.get(&job_id).is_some_and(|j| j.pass == Pass::Live) {
            self.jobs.remove(&job_id);
            true
        } else {
            false
        }
    }

    /// Number of work items handed out and not yet answered.
    pub fn pending_jobs(&self) -> usize {
        let diarization = matches!(self.diarization, Diarization::Asked(_)) as usize;
        self.jobs.len()
            + self.vad_jobs.len()
            + self.embeds.values().filter(|e| e.answer.is_none()).count()
            + diarization
    }

    /// Everything transcribed so far, in time order.
    pub fn transcript(&self) -> Transcript {
        let mut segments: Vec<Segment> = self.segments.values().cloned().collect();
        segments.sort_by(|a, b| a.start.total_cmp(&b.start));
        let mut transcript = Transcript {
            schema_version: TRANSCRIPT_SCHEMA_WRITTEN,
            duration: samples_to_secs(self.pushed),
            segments,
            speakers: Vec::new(),
            suggestions: Vec::new(),
            dismissed: Vec::new(),
        };
        transcript.refresh_speakers();
        transcript
    }

    /// One frame of audio: decided right away (energy), or queued for the host's VAD.
    fn consume(&mut self, frame: &[f32], windows: &mut Vec<VadWindow>, out: &mut Vec<Output>) {
        match self.cfg.segmenter {
            Segmenter::Energy => self.energy_frame(rms(frame), out),
            Segmenter::Vad => {
                let start = self.vad_cursor;
                self.vad_cursor += frame.len() as u64;
                let sub = (self.cfg.frame_samples as usize).max(1);
                let (quiet_at, quiet_rms) = frame
                    .chunks(sub)
                    .enumerate()
                    .map(|(i, c)| (start + (i * sub + c.len() / 2) as u64, rms(c)))
                    .min_by(|a, b| a.1.total_cmp(&b.1))
                    .unwrap_or((start, 0.0));
                windows.push(VadWindow {
                    start,
                    end: start + frame.len() as u64,
                    quiet_at,
                    quiet_rms,
                });
            }
        }
    }

    fn request_vad(&mut self, windows: Vec<VadWindow>, out: &mut Vec<Output>) {
        let (Some(first), Some(last)) = (windows.first(), windows.last()) else {
            return;
        };
        let job_id = self.next_job;
        self.next_job += 1;
        out.push(Output::RunVad {
            job: VadJob {
                job_id,
                start_sample: first.start,
                end_sample: last.end,
                frame_samples: self.cfg.vad_frame_samples,
            },
        });
        self.vad_jobs.push_back((job_id, windows));
    }

    fn finish_if_done(&mut self, out: &mut Vec<Output>) {
        if !self.finishing || !self.vad_jobs.is_empty() {
            return;
        }
        if let Some(u) = self.utt.take() {
            let end = (u.last_speech_end + ms_to_samples(self.cfg.post_roll_ms)).min(self.pos);
            self.close(u, end, out);
        }
        self.request_diarization(out);
        self.apply_final_speakers(out);
    }

    fn energy_frame(&mut self, rms: f32, out: &mut Vec<Output>) {
        let fs = self.cfg.frame_samples as u64;
        let start = self.pos;
        let end = start + fs;
        self.pos = end;
        let threshold = self.cfg.min_rms.max(self.noise * self.cfg.speech_ratio);
        // Hysteresis: inside an utterance, half the threshold still counts as speech.
        let speech = if self.utt.is_some() {
            rms > threshold * 0.5
        } else {
            rms > threshold
        };
        // Noise floor: only from non-speech frames outside utterances, ignoring digital silence.
        if !speech && self.utt.is_none() && rms > 1e-5 {
            self.noise = if self.noise == 0.0 {
                rms
            } else {
                0.95 * self.noise + 0.05 * rms
            };
        }
        self.step(
            Frame {
                start,
                end,
                speech,
                score: rms,
                rms,
                cut_at: start + fs / 2,
            },
            out,
        );
    }

    fn step(&mut self, f: Frame, out: &mut Vec<Output>) {
        let candidate = CutCandidate {
            start: f.start,
            len: f.end - f.start,
            score: f.score,
            rms: f.rms,
            cut_at: f.cut_at,
        };
        let Some(mut u) = self.utt.take() else {
            if f.speech {
                let id = self.next_segment;
                self.next_segment += 1;
                self.utt = Some(OpenUtterance {
                    id,
                    start: f.start.saturating_sub(ms_to_samples(self.cfg.pre_roll_ms)),
                    cut: None,
                    last_speech_end: f.end,
                    speech_samples: f.end - f.start,
                    last_live_at: f.end,
                    announced: false,
                    frames: vec![candidate],
                });
            }
            return;
        };

        u.frames.push(candidate);
        if u.cut.is_some_and(|cut| f.end <= cut.speech_until) {
            // Resumed at a cut: these frames were heard before it was decided (the tail below).
            u.speech_samples += f.end - f.start;
            self.utt = Some(u);
            return;
        }
        if f.speech {
            u.last_speech_end = f.end;
            u.speech_samples += f.end - f.start;
        }
        let end = f.end;

        if end - u.last_speech_end >= ms_to_samples(self.cfg.min_silence_ms) {
            let close_at = (u.last_speech_end + ms_to_samples(self.cfg.post_roll_ms)).min(end);
            self.close(u, close_at, out);
            return;
        }

        if end - u.start >= ms_to_samples(self.cfg.max_utterance_ms) {
            // Cut at the quietest frame of the last 3 seconds and keep going.
            let window_start = end.saturating_sub(ms_to_samples(3_000));
            let cut = u
                .frames
                .iter()
                .filter(|c| c.start >= window_start)
                .min_by(|a, b| a.score.total_cmp(&b.score).then(a.rms.total_cmp(&b.rms)))
                .map(|c| c.cut_at)
                .unwrap_or(end);
            let tail: Vec<CutCandidate> = u
                .frames
                .iter()
                .copied()
                .filter(|c| c.start >= cut)
                .collect();
            let tail_speech = tail.iter().map(|c| c.len).sum();
            let id = self.next_segment;
            self.next_segment += 1;
            self.close(u, cut, out);
            self.utt = Some(OpenUtterance {
                id,
                start: cut,
                cut: Some(Cut {
                    resume_at: tail.first().map_or(end, |c| c.start),
                    speech_until: end,
                }),
                last_speech_end: end,
                speech_samples: tail_speech,
                last_live_at: end,
                announced: false,
                frames: tail,
            });
            return;
        }

        if self.cfg.live_interval_ms > 0
            && end - u.last_live_at >= ms_to_samples(self.cfg.live_interval_ms)
            && u.speech_samples >= ms_to_samples(self.cfg.min_speech_ms)
            && !self.jobs.values().any(|j| j.pass == Pass::Live)
        {
            u.last_live_at = end;
            u.announced = true;
            out.push(self.job(&u, Pass::Live, end));
        }
        self.utt = Some(u);
    }

    fn close(&mut self, u: OpenUtterance, end: u64, out: &mut Vec<Output>) {
        if u.speech_samples >= ms_to_samples(self.cfg.min_speech_ms) {
            out.push(self.job(&u, Pass::Final, end));
            self.last_closed_end = Some(end);
        } else if u.announced {
            self.segments.remove(&u.id);
            out.push(Output::SegmentRemoved { segment_id: u.id });
        }
    }

    fn job(&mut self, u: &OpenUtterance, pass: Pass, end_sample: u64) -> Output {
        let (segment_id, start_sample) = (u.id, u.start);
        let job_id = self.next_job;
        self.next_job += 1;
        let context_start_sample = match pass {
            Pass::Final => start_sample.saturating_sub(ms_to_samples(self.cfg.left_context_ms)),
            Pass::Live if self.cfg.live_window_ms > 0 => {
                start_sample.max(end_sample.saturating_sub(ms_to_samples(self.cfg.live_window_ms)))
            }
            Pass::Live => start_sample,
        };
        // Split context words from this segment's words halfway through the silence
        // between the previous segment and this one; word times can be off by a frame or two.
        let keep_from_sample = match (pass, self.last_closed_end) {
            (Pass::Final, Some(prev_end)) if prev_end <= start_sample => {
                (prev_end + start_sample) / 2
            }
            (Pass::Final, Some(_)) => start_sample,
            (Pass::Live, _) if context_start_sample > start_sample => {
                context_start_sample + ms_to_samples(LIVE_OVERLAP_MS)
            }
            _ => 0,
        };
        self.jobs.insert(
            job_id,
            PendingJob {
                segment_id,
                prev_closed_end: self.last_closed_end,
                cut: u.cut,
                pass,
                context_start_sample,
                keep_from_sample,
                start_sample,
                end_sample,
            },
        );
        Output::RunAsr {
            job: AsrJob {
                job_id,
                segment_id,
                pass,
                context_start_sample,
                start_sample,
                end_sample,
                hotwords: self.cfg.hotwords.clone(),
            },
        }
    }
}

fn rms(frame: &[f32]) -> f32 {
    if frame.is_empty() {
        return 0.0;
    }
    let sum: f32 = frame.iter().map(|x| x * x).sum();
    (sum / frame.len() as f32).sqrt()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(secs: f64, amp: f32) -> Vec<f32> {
        let n = (secs * SAMPLE_RATE as f64) as usize;
        (0..n).map(|i| amp * ((i as f32) * 0.07).sin()).collect()
    }

    fn run(core: &mut Core, audio: &[f32]) -> Vec<Output> {
        let mut outs = Vec::new();
        for chunk in audio.chunks(320) {
            outs.extend(core.push_audio(chunk));
        }
        outs.extend(core.finish());
        outs
    }

    /// Reference numbers every host must reproduce: 10 synthetic minutes (seed 42), 20 ms pushes,
    /// the fake engine answering each job with the slice from its context start. SttKit's
    /// `roundTripMatchesRustHost` test asserts the same values.
    #[test]
    fn synthetic_round_trip_reference() {
        let audio = crate::synth::synthetic_audio(600, 42);
        let mut core = Core::new(CoreConfig::default());
        let (mut finals, mut queue) = (Vec::new(), std::collections::VecDeque::new());
        let mut drain = |core: &mut Core, outs: Vec<Output>, finals: &mut Vec<Segment>| {
            queue.extend(outs);
            while let Some(o) = queue.pop_front() {
                match o {
                    Output::RunAsr { job } => queue.extend(core.submit_asr(
                        job.job_id,
                        crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                    )),
                    Output::SegmentFinalized { segment } => finals.push(segment),
                    _ => {}
                }
            }
        };
        for chunk in audio.chunks(320) {
            let outs = core.push_audio(chunk);
            drain(&mut core, outs, &mut finals);
        }
        let outs = core.finish();
        drain(&mut core, outs, &mut finals);
        let words: usize = finals
            .iter()
            .flat_map(|s| &s.sentences)
            .map(|s| s.words.len())
            .sum();
        assert_eq!((finals.len(), words), (88, 907));
    }

    #[test]
    fn a_config_without_a_language_is_dutch() {
        let cfg: CoreConfig = serde_json::from_str("{}").unwrap();
        assert_eq!(cfg.language, SpokenLanguage::Nl);
        let json = serde_json::to_string(&CoreConfig::default()).unwrap();
        assert!(json.contains(r#""language":"nl""#), "{json}");
        let cfg: CoreConfig = serde_json::from_str(r#"{"language":"en"}"#).unwrap();
        assert_eq!(cfg.language, SpokenLanguage::En);
    }

    fn vad_jobs(outs: &[Output]) -> Vec<VadJob> {
        outs.iter()
            .filter_map(|o| match o {
                Output::RunVad { job } => Some(job.clone()),
                _ => None,
            })
            .collect()
    }

    /// Feeds `secs` of audio in 1 s pushes; the "detector" says speech for frames in `speech`.
    fn run_vad(secs: f64, speech: std::ops::Range<u64>) -> (Core, Vec<Output>) {
        let mut core = Core::new(CoreConfig {
            speakers: false,
            ..CoreConfig::import()
        });
        let audio = tone(secs, 0.1);
        let mut outs = Vec::new();
        let answer = |core: &mut Core, new: Vec<Output>, outs: &mut Vec<Output>| {
            for job in vad_jobs(&new) {
                let fs = job.frame_samples as u64;
                let probs = (job.start_sample..job.end_sample)
                    .step_by(fs as usize)
                    .map(|s| {
                        if speech.contains(&(s / fs)) {
                            0.9
                        } else {
                            0.05
                        }
                    })
                    .collect();
                outs.extend(core.submit_vad(job.job_id, probs));
            }
            outs.extend(new);
        };
        for chunk in audio.chunks(16_000) {
            let new = core.push_audio(chunk);
            answer(&mut core, new, &mut outs);
        }
        let new = core.finish();
        answer(&mut core, new, &mut outs);
        (core, outs)
    }

    #[test]
    fn vad_frames_are_requested_in_consecutive_jobs() {
        let (core, outs) = run_vad(5.1, 0..0);
        let jobs = vad_jobs(&outs);
        assert_eq!(jobs[0].start_sample, 0);
        for w in jobs.windows(2) {
            assert_eq!(w[0].end_sample, w[1].start_sample);
        }
        // the last, partial frame is requested by finish()
        assert_eq!(jobs.last().unwrap().end_sample, 81_600);
        assert_eq!(core.pending_jobs(), 0);
        assert!(final_jobs(&outs).is_empty());
    }

    #[test]
    fn vad_speech_becomes_an_utterance() {
        // frames 4..12 (1.024 s .. 3.072 s) are speech
        let (_, outs) = run_vad(6.0, 4..12);
        let jobs = final_jobs(&outs);
        assert_eq!(jobs.len(), 1);
        assert!((samples_to_secs(jobs[0].start_sample) - (1.024 - 0.2)).abs() < 1e-3);
        assert!((samples_to_secs(jobs[0].end_sample) - (3.072 + 0.4)).abs() < 1e-3);
    }

    #[test]
    fn vad_speech_open_at_the_end_is_closed_by_finish() {
        let (_, outs) = run_vad(3.0, 4..100);
        let jobs = final_jobs(&outs);
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0].end_sample, 48_000);
    }

    #[test]
    fn vad_answers_out_of_order_wait_for_earlier_ones() {
        let mut core = Core::new(CoreConfig::import());
        let first = vad_jobs(&core.push_audio(&tone(1.0, 0.1)));
        let second = vad_jobs(&core.push_audio(&tone(1.0, 0.1)));
        assert_eq!(core.pending_jobs(), 2);
        assert!(core.submit_vad(second[0].job_id, vec![0.9; 4]).is_empty());
        assert_eq!(core.pending_jobs(), 2);
        core.submit_vad(first[0].job_id, vec![0.9; 3]);
        assert_eq!(core.pending_jobs(), 0);
        // unknown or repeated job ids are ignored
        assert!(core.submit_vad(first[0].job_id, vec![0.9; 3]).is_empty());
    }

    #[test]
    fn long_vad_speech_is_cut_at_the_least_speechlike_frame() {
        let mut core = Core::new(CoreConfig::import());
        let mut outs = Vec::new();
        let audio = tone(40.0, 0.1);
        for chunk in audio.chunks(16_000) {
            for job in vad_jobs(&core.push_audio(chunk)) {
                let fs = job.frame_samples as u64;
                // all speech, except frame 90 (23.04 s) which is a little less sure
                let probs = (job.start_sample..job.end_sample)
                    .step_by(fs as usize)
                    .map(|s| if s / fs == 90 { 0.6 } else { 0.95 })
                    .collect();
                outs.extend(core.submit_vad(job.job_id, probs));
            }
        }
        let jobs = final_jobs(&outs);
        assert_eq!(jobs.len(), 1);
        let cut = samples_to_secs(jobs[0].end_sample);
        assert!((23.04..23.04 + 0.256).contains(&cut), "cut at {cut}");
    }

    #[test]
    fn transcript_tracks_segments() {
        let mut core = Core::new(CoreConfig::default());
        let mut audio = tone(0.5, 0.0);
        audio.extend(tone(2.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        let jobs = final_jobs(&run(&mut core, &audio));
        let res = AsrResult {
            kind: TokenKind::Word,
            tokens: vec![Token {
                text: "Hallo.".into(),
                start: 0.5,
                end: 0.9,
                confidence: 0.9,
            }],
        };
        core.submit_asr(jobs[0].job_id, res);
        let t = core.transcript();
        assert_eq!(t.segments.len(), 1);
        assert_eq!(t.word_count(), 1);
        assert!((t.duration - 3.5).abs() < 1e-9);
        assert_eq!(Transcript::from_json(&t.to_json()).unwrap(), t);
    }

    fn final_jobs(outs: &[Output]) -> Vec<AsrJob> {
        outs.iter()
            .filter_map(|o| match o {
                Output::RunAsr { job } if job.pass == Pass::Final => Some(job.clone()),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn two_utterances_separated_by_silence() {
        let mut audio = tone(0.5, 0.0);
        audio.extend(tone(2.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        audio.extend(tone(1.5, 0.2));
        audio.extend(tone(1.0, 0.0));
        let mut core = Core::new(CoreConfig::default());
        let jobs = final_jobs(&run(&mut core, &audio));
        assert_eq!(jobs.len(), 2);
        // first utterance: speech 0.5 s .. 2.5 s, with 200 ms pre-roll and 400 ms post-roll
        assert!((samples_to_secs(jobs[0].start_sample) - 0.3).abs() < 0.04);
        assert!((samples_to_secs(jobs[0].end_sample) - 2.9).abs() < 0.04);
        assert_eq!(jobs[0].context_start_sample, 0);
        assert_eq!(
            jobs[1].context_start_sample,
            jobs[1].start_sample - ms_to_samples(4_000).min(jobs[1].start_sample)
        );
        assert!((samples_to_secs(jobs[1].start_sample) - 3.3).abs() < 0.04);
    }

    #[test]
    fn long_speech_is_cut_below_max_length() {
        let audio = tone(70.0, 0.2);
        let mut core = Core::new(CoreConfig::default());
        let jobs = final_jobs(&run(&mut core, &audio));
        assert!(jobs.len() >= 3);
        for j in &jobs {
            assert!(j.end_sample - j.start_sample <= ms_to_samples(25_000));
        }
        // contiguous coverage
        for w in jobs.windows(2) {
            assert_eq!(w[0].end_sample, w[1].start_sample);
        }
    }

    #[test]
    fn words_in_left_context_are_dropped() {
        let mut audio = tone(1.0, 0.0);
        audio.extend(tone(1.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        audio.extend(tone(1.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        let mut core = Core::new(CoreConfig {
            live_interval_ms: 0,
            ..CoreConfig::default()
        });
        let jobs = final_jobs(&run(&mut core, &audio));
        let second = &jobs[1];
        assert_eq!(second.context_start_sample, 0);
        // the engine saw the whole first 3.x seconds: one word per utterance
        let seg_offset = samples_to_secs(second.start_sample);
        let res = AsrResult {
            kind: TokenKind::Word,
            tokens: vec![
                Token {
                    text: "eerste".into(),
                    start: 1.2,
                    end: 1.6,
                    confidence: 1.0,
                },
                Token {
                    text: "tweede.".into(),
                    start: seg_offset + 0.3,
                    end: seg_offset + 0.7,
                    confidence: 1.0,
                },
            ],
        };
        let Output::SegmentFinalized { segment } = &core.submit_asr(second.job_id, res)[0] else {
            panic!()
        };
        assert_eq!(segment.sentences.len(), 1);
        assert_eq!(segment.sentences[0].text, "tweede.");
        assert!((segment.sentences[0].start - (seg_offset + 0.3)).abs() < 1e-9);
    }

    #[test]
    fn short_click_is_dropped() {
        let mut audio = tone(1.0, 0.0);
        audio.extend(tone(0.1, 0.3));
        audio.extend(tone(1.0, 0.0));
        let mut core = Core::new(CoreConfig::default());
        assert!(final_jobs(&run(&mut core, &audio)).is_empty());
    }

    fn live_jobs(outs: &[Output]) -> Vec<AsrJob> {
        outs.iter()
            .filter_map(|o| match o {
                Output::RunAsr { job } if job.pass == Pass::Live => Some(job.clone()),
                _ => None,
            })
            .collect()
    }

    /// 0.2 s of silence, `secs` of loud tone, 1 s of silence.
    fn one_utterance(secs: f64) -> Vec<f32> {
        let mut audio = tone(0.2, 0.0);
        audio.extend(tone(secs, 0.2));
        audio.extend(tone(1.0, 0.0));
        audio
    }

    #[test]
    fn only_one_live_job_waits_at_a_time() {
        let mut core = Core::new(CoreConfig::default());
        let outs = run(&mut core, &one_utterance(12.0));
        assert_eq!(live_jobs(&outs).len(), 1);
    }

    #[test]
    fn a_cancelled_live_job_makes_room_for_the_next() {
        let mut core = Core::new(CoreConfig::default());
        let (mut live, mut outs) = (Vec::new(), Vec::new());
        for chunk in one_utterance(12.0).chunks(320) {
            let new = core.push_audio(chunk);
            for job in live_jobs(&new) {
                assert!(core.cancel_live(job.job_id));
                live.push(job);
            }
            outs.extend(new);
        }
        assert!(live.len() >= 4, "{} live jobs", live.len());
        outs.extend(core.finish());
        let fin = final_jobs(&outs);
        assert!(!core.cancel_live(fin[0].job_id), "final jobs stay");
        assert_eq!(core.pending_jobs(), 1);
    }

    #[test]
    fn live_pass_is_capped_and_keeps_earlier_words() {
        let mut core = Core::new(CoreConfig::default());
        let mut last_live = None;
        let mut capped = 0;
        for chunk in one_utterance(12.0).chunks(320) {
            for job in live_jobs(&core.push_audio(chunk)) {
                assert!(job.end_sample - job.context_start_sample <= ms_to_samples(6_000));
                if job.context_start_sample > job.start_sample {
                    capped += 1;
                }
                let ev = core.submit_asr(
                    job.job_id,
                    crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                );
                if let Some(Output::SegmentUpdated { segment }) = ev.into_iter().next() {
                    last_live = Some(segment);
                }
            }
        }
        assert!(capped >= 2, "long utterances use a capped window");
        // The latest live text still starts at the beginning of the utterance...
        let segment = last_live.expect("live text");
        let words: Vec<&Word> = segment.sentences.iter().flat_map(|s| &s.words).collect();
        assert!(words[0].start < segment.start + 0.5);
        // ...in time order, without a word twice where the windows meet.
        assert!(words
            .windows(2)
            .all(|w| (w[1].start + w[1].end) / 2.0 >= w[0].end));
        // 3 fake tokens per second, two per word: about 1.5 words per second of utterance.
        let expected = (segment.end - segment.start) * 1.5;
        assert!(
            (words.len() as f64 - expected).abs() <= 3.0,
            "{} words",
            words.len()
        );
    }

    /// Runs `audio` in 20 ms pushes, answering every job at once; returns the final segments.
    /// With `crash_at`, stops after the first push past that sample that asks for a final pass,
    /// leaving it unanswered, and returns the checkpoint as well.
    /// Answers every work item at once with the fakes, slicing `audio` (the whole recording).
    fn drain(core: &mut Core, outs: Vec<Output>, audio: &[f32], finals: &mut Vec<Segment>) -> bool {
        drain_with(core, outs, audio, finals, &|turns| turns, false)
    }

    /// [`drain`], with the speaker turns of the final pass changed by `diarized`.
    fn drain_with(
        core: &mut Core,
        outs: Vec<Output>,
        audio: &[f32],
        finals: &mut Vec<Segment>,
        diarized: &dyn Fn(Vec<SpeakerTurn>) -> Vec<SpeakerTurn>,
        prefer_written: bool,
    ) -> bool {
        let mut speakers_updated = false;
        let mut queue: std::collections::VecDeque<Output> = outs.into();
        while let Some(o) = queue.pop_front() {
            match o {
                Output::RunAsr { job } => queue.extend(core.submit_asr(
                    job.job_id,
                    crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                )),
                Output::RunEmbedding { job } => {
                    let embeddings = job
                        .windows
                        .iter()
                        .map(|w| {
                            crate::synth::fake_embedding(
                                &audio[w.start_sample as usize..w.end_sample as usize],
                            )
                        })
                        .collect();
                    queue.extend(core.submit_embedding(job.job_id, embeddings))
                }
                Output::RunDiarization { job } => queue.extend(core.submit_diarization(
                    job.job_id,
                    diarized(crate::synth::fake_diarization(
                        &audio[..job.end_sample as usize],
                    )),
                )),
                Output::RunScoring { job } => {
                    let scores = job
                        .candidates
                        .iter()
                        .map(|c| crate::synth::fake_scores(c, prefer_written))
                        .collect();
                    queue.extend(core.submit_scores(job.job_id, scores))
                }
                Output::SegmentFinalized { segment } => finals.push(segment),
                Output::SpeakersUpdated => speakers_updated = true,
                _ => {}
            }
        }
        speakers_updated
    }

    /// Pushes `audio[from..]` in 20 ms chunks and answers everything; stops (crashes) at the
    /// first final job at or after `crash_at`, returning the checkpoint.
    fn run_answering(
        core: &mut Core,
        audio: &[f32],
        from: usize,
        crash_at: Option<usize>,
    ) -> (Vec<Segment>, Option<Checkpoint>) {
        run_answering_with(core, audio, from, crash_at, None)
    }

    /// [`run_answering`], changing the word list to `change.1` before the chunk at sample
    /// `change.0` (or the first chunk, when `from` is past it: a resumed run makes the change
    /// again, as a host does).
    fn run_answering_with(
        core: &mut Core,
        audio: &[f32],
        from: usize,
        crash_at: Option<usize>,
        change: Option<(usize, &[Term])>,
    ) -> (Vec<Segment>, Option<Checkpoint>) {
        let mut finals = Vec::new();
        let mut changed = false;
        let mut i = from;
        while i < audio.len() {
            if let Some((_, terms)) = change.filter(|(at, _)| !changed && i >= *at) {
                core.set_vocabulary(terms.to_vec());
                changed = true;
            }
            let end = (i + 320).min(audio.len());
            let outs = core.push_audio(&audio[i..end]);
            i = end;
            if crash_at.is_some_and(|c| i >= c) && !final_jobs(&outs).is_empty() {
                return (finals, Some(core.checkpoint()));
            }
            drain(core, outs, audio, &mut finals);
        }
        let outs = core.finish();
        drain(core, outs, audio, &mut finals);
        assert_eq!(core.pending_jobs(), 0);
        (finals, None)
    }

    /// A core with [`crate::synth::fake_pieces`], as a host gives it its model's pieces.
    fn core_with_pieces(cfg: CoreConfig) -> Core {
        let mut core = Core::new(cfg);
        core.set_token_pieces(crate::synth::fake_pieces());
        core
    }

    fn assert_resume_matches(cfg: CoreConfig, audio: &[f32], crashes: &[usize]) {
        assert_resume_matches_with(cfg, audio, crashes, None);
    }

    /// Resuming after each crash gives the uninterrupted run's segments, transcript and word
    /// list, with the word list changed by `change` (see [`run_answering_with`]). Returns the
    /// uninterrupted core.
    fn assert_resume_matches_with(
        cfg: CoreConfig,
        audio: &[f32],
        crashes: &[usize],
        change: Option<(usize, &[Term])>,
    ) -> Core {
        let mut core = core_with_pieces(cfg.clone());
        let (whole, _) = run_answering_with(&mut core, audio, 0, None, change);
        let whole_transcript = core.transcript();
        for &crash in crashes {
            let mut crashed = core_with_pieces(cfg.clone());
            let (before, checkpoint) =
                run_answering_with(&mut crashed, audio, 0, Some(crash), change);
            let checkpoint = checkpoint.expect("crashed");
            // What the host stored survives the round trip through JSON.
            let checkpoint: Checkpoint =
                serde_json::from_str(&serde_json::to_string(&checkpoint).unwrap()).unwrap();
            let mut resumed = Core::resume(cfg.clone(), &checkpoint, before.clone());
            resumed.set_token_pieces(crate::synth::fake_pieces());
            let at = checkpoint.resume_sample as usize;
            let (after, _) = run_answering_with(&mut resumed, audio, at, None, change);
            let mut combined: Vec<Segment> = before
                .into_iter()
                .filter(|s| s.id < checkpoint.next_segment_id)
                .chain(after)
                .collect();
            combined.sort_by_key(|s| s.id);
            assert_eq!(combined, whole, "crash at {} s", crash / 16_000);
            assert_eq!(
                resumed.transcript(),
                whole_transcript,
                "crash at {} s",
                crash / 16_000
            );
            assert_eq!(
                resumed.transcript().duration,
                samples_to_secs(audio.len() as u64)
            );
            assert_eq!(
                resumed.vocabulary(),
                core.vocabulary(),
                "crash at {} s",
                crash / 16_000
            );
            assert_eq!(
                resumed.history,
                core.history,
                "crash at {} s",
                crash / 16_000
            );
        }
        core
    }

    #[test]
    fn resume_from_checkpoint_matches_an_uninterrupted_run() {
        let audio = crate::synth::synthetic_audio(180, 7);
        assert_resume_matches(
            CoreConfig::default(),
            &audio,
            &[40 * 16_000, 95 * 16_000, 150 * 16_000],
        );
    }

    /// What a host keeps at a checkpoint: the checkpoint, how many final segments it has written,
    /// and its detector's memory at the resume point (None: it never stopped there).
    type Kept = (Checkpoint, usize, Option<f32>);

    /// Two minutes and a bit of mostly speech, with dips too short to end an utterance: long ones
    /// are cut in the middle. Not a whole number of VAD frames.
    fn long_speech(seed: u64) -> Vec<f32> {
        let mut state = seed;
        let mut random = move || {
            state = state
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            (state >> 40) as f32 / (1u64 << 24) as f32
        };
        let mut audio = Vec::new();
        while audio.len() < 130 * 16_000 {
            let (secs, amp) = match random() {
                r if r < 0.006 => (1.5, 0.0),
                r if r < 0.2 => (0.1 + 0.4 * random() as f64, 0.01),
                _ => (0.1 + 0.4 * random() as f64, 0.3 + 0.4 * random()),
            };
            audio.extend(tone(secs, amp));
        }
        audio
    }

    /// Runs `audio[from..]` through a host with a detector that has memory, like Silero: each
    /// probability depends on the frame's own samples and on everything heard before. Answers
    /// final passes once more than `lag` wait. Returns what was kept after every final segment.
    fn run_hearing(
        core: &mut Core,
        audio: &[f32],
        from: u64,
        mut memory: f32,
        lag: usize,
    ) -> (Vec<Segment>, Vec<Kept>) {
        let (mut finals, mut kept) = (Vec::new(), Vec::new());
        let mut states = HashMap::from([(from, memory)]);
        let mut waiting = VecDeque::new();
        let mut chunks = audio[from as usize..].chunks(1_024);
        let mut ended = false;
        while !ended {
            let (outs, lag) = match chunks.next() {
                Some(chunk) => (core.push_audio(chunk), lag),
                None => {
                    ended = true;
                    (core.finish(), 0)
                }
            };
            let written = finals.len();
            let mut queue = VecDeque::from(outs);
            loop {
                let Some(o) = queue.pop_front() else {
                    if waiting.len() <= lag {
                        break;
                    }
                    queue.extend(waiting.pop_front());
                    let Some(Output::RunAsr { job }) = queue.pop_front() else {
                        unreachable!()
                    };
                    let n = job.end_sample - job.context_start_sample;
                    queue.extend(core.submit_asr(job.job_id, crate::synth::fake_asr(n)));
                    continue;
                };
                match o {
                    Output::RunVad { job } => {
                        let range = job.start_sample as usize..job.end_sample as usize;
                        let mut at = job.start_sample;
                        let mut probabilities = Vec::new();
                        for frame in audio[range].chunks(job.frame_samples as usize) {
                            memory = 0.4 * memory + 0.6 * (rms(frame) * 2.5).min(1.0);
                            probabilities.push(memory);
                            at += frame.len() as u64;
                            states.insert(at, memory);
                        }
                        queue.extend(core.submit_vad(job.job_id, probabilities));
                    }
                    Output::RunAsr { ref job } if job.pass == Pass::Final => waiting.push_back(o),
                    o => {
                        let mut more = Vec::new();
                        drain(core, vec![o], audio, &mut more);
                        finals.extend(more);
                    }
                }
            }
            if finals.len() > written {
                let checkpoint = core.checkpoint();
                let state = states.get(&checkpoint.resume_sample).copied();
                kept.push((checkpoint, finals.len(), state));
            }
        }
        assert_eq!(core.pending_jobs(), 0);
        (finals, kept)
    }

    /// Resuming from every checkpoint in `kept` gives the rest of the run: the same transcript,
    /// and (without `lag`) the same checkpoints after it, so a second crash changes nothing either.
    fn assert_resumes_anywhere(
        cfg: &CoreConfig,
        audio: &[f32],
        whole: &Transcript,
        (finals, kept): &(Vec<Segment>, Vec<Kept>),
        lag: usize,
    ) {
        for (i, (checkpoint, written, state)) in kept.iter().enumerate() {
            let at = checkpoint.resume_sample;
            let case = format!("lag {lag}, checkpoint {i} at sample {at}");
            let state = state.unwrap_or_else(|| panic!("no detector state: {case}"));
            let line = journal_checkpoint_line(checkpoint);
            let read = read_journal(&line).checkpoint.expect("reads back");
            let before = finals[..*written].to_vec();
            let mut resumed = Core::resume(cfg.clone(), &read, before);
            let (_, after) = run_hearing(&mut resumed, audio, at, state, lag);
            assert_eq!(resumed.transcript(), *whole, "{case}");
            if lag == 0 {
                let rest: Vec<_> = after.iter().map(|k| (&k.0, k.2)).collect();
                let expected: Vec<_> = kept[i + 1..].iter().map(|k| (&k.0, k.2)).collect();
                assert_eq!(rest, expected, "{case}");
            }
        }
    }

    #[test]
    fn resume_in_the_middle_of_speech_matches_an_uninterrupted_run() {
        for cfg in [CoreConfig::import(), CoreConfig::live()] {
            let cfg = CoreConfig {
                speakers: false,
                ..cfg
            };
            for seed in 1..=8 {
                let audio = long_speech(seed);
                for lag in [0, 2] {
                    let mut core = Core::new(cfg.clone());
                    let run = run_hearing(&mut core, &audio, 0, 0.0, lag);
                    let cuts = run.0.windows(2).filter(|s| s[0].end == s[1].start).count();
                    assert!(cuts >= 1, "seed {seed}: no utterance was cut");
                    assert_resumes_anywhere(&cfg, &audio, &core.transcript(), &run, lag);
                }
            }
        }
    }

    #[test]
    fn resume_right_after_a_cut_when_speech_stops_there_matches_an_uninterrupted_run() {
        // Speech to just past 25 s, cut at the dip, stops soon after: the rest of the utterance
        // then is mostly what was heard before the cut was decided, which a resume counts again.
        let cfg = CoreConfig {
            speakers: false,
            ..CoreConfig::import()
        };
        let mut short_rests = 0;
        for tenths in 10..22 {
            let mut audio = Vec::new();
            for (secs, amp) in [
                (1.0, 0.0),
                (22.5, 0.5),
                (0.3, 0.01),
                (tenths as f64 * 0.1, 0.5),
                (2.0, 0.0),
                (3.0, 0.5),
                (1.0, 0.0),
            ] {
                audio.extend(tone(secs, amp));
            }
            let mut core = Core::new(cfg.clone());
            let run = run_hearing(&mut core, &audio, 0, 0.0, 0);
            let whole = core.transcript();
            for cut in run.1.iter().filter_map(|k| k.0.continued.as_ref()) {
                let start = samples_to_secs(cut.start_sample);
                let until = samples_to_secs(cut.speech_until_sample);
                short_rests += whole
                    .segments
                    .iter()
                    .filter(|s| s.start == start && s.end < until + 1.0)
                    .count();
            }
            assert_resumes_anywhere(&cfg, &audio, &whole, &run, 0);
        }
        assert!(short_rests > 0, "speech never stopped right after a cut");
    }

    /// Runs `audio[from..]`, answering everything at once. Returns a checkpoint taken before each
    /// voice embedding is answered, with the final segments until then and whether the utterance
    /// waiting for it began at a cut.
    fn run_asking_before_embeddings(
        core: &mut Core,
        audio: &[f32],
        from: u64,
    ) -> Vec<(Checkpoint, Vec<Segment>, bool)> {
        let (mut finals, mut kept) = (Vec::new(), Vec::new());
        let mut chunks = audio[from as usize..].chunks(1_024);
        let mut ended = false;
        while !ended {
            let mut queue = VecDeque::from(match chunks.next() {
                Some(chunk) => core.push_audio(chunk),
                None => {
                    ended = true;
                    core.finish()
                }
            });
            while let Some(o) = queue.pop_front() {
                match o {
                    Output::RunVad { job } => {
                        let range = job.start_sample as usize..job.end_sample as usize;
                        let probabilities = audio[range]
                            .chunks(job.frame_samples as usize)
                            .map(|frame| (rms(frame) * 2.5).min(1.0))
                            .collect();
                        queue.extend(core.submit_vad(job.job_id, probabilities));
                    }
                    Output::RunAsr { job } => {
                        let n = job.end_sample - job.context_start_sample;
                        queue.extend(core.submit_asr(job.job_id, crate::synth::fake_asr(n)));
                    }
                    o => {
                        if matches!(o, Output::RunEmbedding { .. }) {
                            let start = core.embeds.values().map(|e| e.start_sample).min();
                            let checkpoint = core.checkpoint();
                            let cut = checkpoint.last_closed_end_sample == start;
                            kept.push((checkpoint, finals.clone(), cut));
                        }
                        drain(core, vec![o], audio, &mut finals);
                    }
                }
            }
        }
        assert_eq!(core.pending_jobs(), 0);
        kept
    }

    #[test]
    fn resume_while_a_cut_utterance_waits_for_its_voice_matches_an_uninterrupted_run() {
        // A host that answers embeddings later may checkpoint when a cut utterance has its text
        // but not its speaker yet (`PendingEmbed::cut`).
        let cfg = CoreConfig {
            live_interval_ms: 0,
            ..CoreConfig::live()
        };
        let mut cuts = 0;
        for seed in 1..=8 {
            let audio = long_speech(seed);
            let mut core = Core::new(cfg.clone());
            let kept = run_asking_before_embeddings(&mut core, &audio, 0);
            let whole = core.transcript();
            for (checkpoint, finals, cut) in kept {
                let at = checkpoint.resume_sample;
                let case = format!("seed {seed}, checkpoint at sample {at}");
                assert_eq!(checkpoint.continued.is_some(), cut, "{case}");
                cuts += usize::from(cut);
                let mut resumed = Core::resume(cfg.clone(), &checkpoint, finals);
                run_asking_before_embeddings(&mut resumed, &audio, at);
                assert_eq!(resumed.transcript(), whole, "{case}");
            }
        }
        assert!(cuts > 0, "no cut utterance waited for its voice");
    }

    #[test]
    fn an_older_checkpoint_in_the_middle_of_speech_still_resumes() {
        // Before `continued`, a checkpoint after a cut was at the cut itself, off the frame grid
        // and without the detector's state. What a core resumed from it keeps is exact again.
        let cfg = CoreConfig {
            speakers: false,
            ..CoreConfig::import()
        };
        let audio = long_speech(1);
        let (finals, kept) = run_hearing(&mut Core::new(cfg.clone()), &audio, 0, 0.0, 0);
        let (checkpoint, written, _) = kept
            .iter()
            .find(|(c, ..)| c.continued.is_some())
            .expect("an utterance was cut");
        let cut = checkpoint.continued.as_ref().unwrap().start_sample;
        assert_ne!(cut % 4_096, 0);
        let line = format!(
            r#"{{"type":"checkpoint","checkpoint":{{"resume_sample":{cut},"next_segment_id":{},"last_closed_end_sample":{cut},"speakers":[]}}}}"#,
            checkpoint.next_segment_id
        );
        let old = read_journal(&line).checkpoint.expect("reads");
        assert_eq!(old.continued, None);
        let before = finals[..*written].to_vec();
        let mut resumed = Core::resume(cfg.clone(), &old, before.clone());
        let (after, kept) = run_hearing(&mut resumed, &audio, cut, 0.0, 0);
        let whole = resumed.transcript();
        assert_eq!(whole.duration, samples_to_secs(audio.len() as u64));
        assert_eq!(whole.segments.len(), before.len() + after.len());
        // A second crash, after this one, changes nothing.
        let finals = [before.clone(), after].concat();
        let kept = kept
            .into_iter()
            .map(|(c, n, state)| (c, before.len() + n, state))
            .collect();
        assert_resumes_anywhere(&cfg, &audio, &whole, &(finals, kept), 0);
    }

    fn word_list(terms: &[&str]) -> Vec<Term> {
        terms
            .iter()
            .map(|t| Term {
                text: t.to_string(),
                alternatives: Vec::new(),
            })
            .collect()
    }

    fn all_words(t: &Transcript) -> Vec<String> {
        t.segments
            .iter()
            .flat_map(|s| s.sentences.iter())
            .flat_map(|s| s.words.iter().map(|w| w.text.clone()))
            .collect()
    }

    /// Runs `audio` with a word list, answering scoring jobs with [`crate::synth::fake_scores`].
    fn run_word_list(terms: &[&str], audio: &[f32], prefer_written: bool) -> (Core, usize) {
        let mut core = core_with_pieces(CoreConfig {
            vocabulary: word_list(terms),
            ..CoreConfig::default()
        });
        run_core(&mut core, audio, prefer_written)
    }

    fn run_core(core: &mut Core, audio: &[f32], prefer_written: bool) -> (Core, usize) {
        let mut finals = Vec::new();
        let mut scoring_jobs = 0;
        let mut outs = core.push_audio(audio);
        outs.extend(core.finish());
        scoring_jobs += outs
            .iter()
            .filter(|o| matches!(o, Output::RunScoring { .. }))
            .count();
        let mut queue: VecDeque<Output> = outs.into();
        while let Some(o) = queue.pop_front() {
            let more = match o {
                Output::RunAsr { job } => core.submit_asr(
                    job.job_id,
                    crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                ),
                Output::RunScoring { job } => {
                    let scores = job
                        .candidates
                        .iter()
                        .map(|c| crate::synth::fake_scores(c, prefer_written))
                        .collect();
                    core.submit_scores(job.job_id, scores)
                }
                Output::SegmentFinalized { segment } => {
                    finals.push(segment);
                    vec![]
                }
                _ => vec![],
            };
            scoring_jobs += more
                .iter()
                .filter(|o| matches!(o, Output::RunScoring { .. }))
                .count();
            queue.extend(more);
        }
        assert_eq!(core.pending_jobs(), 0);
        let cfg = core.config().clone();
        (std::mem::replace(core, Core::new(cfg)), scoring_jobs)
    }

    #[test]
    fn a_word_list_term_replaces_what_sounds_like_it_when_it_scores_well() {
        let audio = crate::synth::synthetic_audio(30, 3);
        let (plain, _) = run_word_list(&[], &audio, false);
        let before = all_words(&plain.transcript());
        assert!(
            before.iter().filter(|w| *w == "woorden.").count() > 30,
            "{before:?}"
        );

        let (core, scoring_jobs) = run_word_list(&["worden"], &audio, false);
        assert!(scoring_jobs > 0);
        let after = core.transcript();
        let words = all_words(&after);
        assert_eq!(words.len(), before.len());
        for (b, a) in before.iter().zip(&words) {
            if b == "woorden." {
                // Capitalized after a full stop, like the words it replaces.
                assert!(a == "worden." || a == "Worden.", "{a}");
            }
        }
        // The term keeps the times of the words it replaced.
        let times = |t: &Transcript| -> Vec<(f64, f64)> {
            t.segments
                .iter()
                .flat_map(|s| s.sentences.iter())
                .flat_map(|s| s.words.iter().map(|w| (w.start, w.end)))
                .collect()
        };
        assert_eq!(times(&after), times(&plain.transcript()));

        // When what was written scores better, it stays.
        let (core, _) = run_word_list(&["worden"], &audio, true);
        assert_eq!(all_words(&core.transcript()), before);
    }

    #[test]
    fn an_alternative_is_written_as_the_term_without_scoring() {
        let audio = crate::synth::synthetic_audio(30, 3);
        // Without the model's pieces nothing can be scored; alternatives are still written.
        let mut core = Core::new(CoreConfig {
            vocabulary: vec![Term {
                text: "Notulist".into(),
                alternatives: vec!["woorden".into()],
            }],
            ..CoreConfig::default()
        });
        let (core, scoring_jobs) = run_core(&mut core, &audio, true);
        assert_eq!(scoring_jobs, 0);
        let words = all_words(&core.transcript());
        assert!(words.iter().filter(|w| *w == "Notulist.").count() > 30);
        assert!(
            words.iter().all(|w| w == "Notulist." || w == "woord"),
            "{words:?}"
        );
    }

    #[test]
    fn a_name_that_is_also_a_word_needs_a_better_score() {
        // "Woorden" differs from what was written only in case: it is written only where it
        // scores better, never on a close score.
        let audio = crate::synth::synthetic_audio(30, 3);
        let (core, scoring_jobs) = run_word_list(&["Woorden"], &audio, true);
        assert!(scoring_jobs > 0);
        assert!(all_words(&core.transcript())
            .iter()
            .any(|w| w == "woorden."));
        let (core, _) = run_word_list(&["Woorden"], &audio, false);
        assert!(!all_words(&core.transcript())
            .iter()
            .any(|w| w == "woorden."));
    }

    #[test]
    fn an_empty_word_list_asks_for_no_scores() {
        let audio = crate::synth::synthetic_audio(30, 3);
        let (_, scoring_jobs) = run_word_list(&[], &audio, false);
        assert_eq!(scoring_jobs, 0);
    }

    #[test]
    fn resume_with_a_word_list_matches_an_uninterrupted_run() {
        let audio = crate::synth::synthetic_audio(180, 7);
        let crashes = [40 * 16_000, 95 * 16_000, 150 * 16_000];
        let vocabulary = word_list(&["worden"]);
        assert_resume_matches(
            CoreConfig {
                vocabulary: vocabulary.clone(),
                ..CoreConfig::default()
            },
            &audio,
            &crashes,
        );
        let (audio, _) = crate::synth::synthetic_conversation(180, 11, 3);
        assert_resume_matches(
            CoreConfig {
                vocabulary,
                ..speaker_config()
            },
            &audio,
            &crashes,
        );
    }

    fn segment_words(s: &Segment) -> Vec<String> {
        s.sentences
            .iter()
            .flat_map(|s| s.words.iter().map(|w| w.text.clone()))
            .collect()
    }

    fn has(s: &Segment, words: &[&str]) -> bool {
        segment_words(s).iter().any(|w| words.contains(&w.as_str()))
    }

    const WORDEN: &[&str] = &["worden.", "Worden."];

    /// Pushes `audio[range]` in 20 ms chunks, answering everything at once.
    fn push_answering(core: &mut Core, audio: &[f32], range: std::ops::Range<usize>) {
        let mut finals = Vec::new();
        let mut i = range.start;
        while i < range.end {
            let end = (i + 320).min(range.end);
            let outs = core.push_audio(&audio[i..end]);
            i = end;
            drain(core, outs, audio, &mut finals);
        }
    }

    /// Answers `queue` with the fakes (no speakers), counting the scoring jobs asked for.
    fn answer_counting(core: &mut Core, outs: Vec<Output>, finals: &mut Vec<Segment>) -> usize {
        let mut scoring_jobs = 0;
        let mut queue: VecDeque<Output> = outs.into();
        while let Some(o) = queue.pop_front() {
            match o {
                Output::RunAsr { job } => queue.extend(core.submit_asr(
                    job.job_id,
                    crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                )),
                Output::RunScoring { job } => {
                    scoring_jobs += 1;
                    let scores = job
                        .candidates
                        .iter()
                        .map(|c| crate::synth::fake_scores(c, false))
                        .collect();
                    queue.extend(core.submit_scores(job.job_id, scores))
                }
                Output::SegmentFinalized { segment } => finals.push(segment),
                _ => {}
            }
        }
        scoring_jobs
    }

    #[test]
    fn resume_with_a_changed_word_list_matches_an_uninterrupted_run() {
        let audio = crate::synth::synthetic_audio(180, 7);
        let crashes = [40 * 16_000, 95 * 16_000, 150 * 16_000];
        let at = 90 * 16_000;
        let worden = word_list(&["worden"]);

        // (a) No list at the start, then "worden".
        let core = assert_resume_matches_with(
            CoreConfig::default(),
            &audio,
            &crashes,
            Some((at, &worden)),
        );
        let vocabulary = core.vocabulary();
        assert_eq!(vocabulary.len(), 1);
        let from = vocabulary[0].from_segment;
        assert!(from > 1, "{vocabulary:?}");
        let t = core.transcript();
        let (before, after): (Vec<&Segment>, Vec<&Segment>) =
            t.segments.iter().partition(|s| s.id < from);
        assert!(before.iter().all(|s| !has(s, WORDEN)));
        assert!(before.iter().any(|s| has(s, &["woorden."])));
        assert!(after.iter().all(|s| !has(s, &["woorden."])));
        assert!(after.iter().any(|s| has(s, WORDEN)));

        // (b) "worden", then a term that replaces it.
        let notulist = vec![Term {
            text: "Notulist".into(),
            alternatives: vec!["woorden".into()],
        }];
        assert_resume_matches_with(
            CoreConfig {
                vocabulary: worden.clone(),
                ..CoreConfig::default()
            },
            &audio,
            &crashes,
            Some((at, &notulist)),
        );

        // (c) With speakers: no list, then "worden".
        let (audio, _) = crate::synth::synthetic_conversation(180, 11, 3);
        assert_resume_matches_with(speaker_config(), &audio, &crashes, Some((at, &worden)));
    }

    #[test]
    fn a_change_lost_in_a_crash_is_made_again_after_resume() {
        let audio = crate::synth::synthetic_audio(180, 7);
        let mut core = core_with_pieces(CoreConfig::default());
        let (before, checkpoint) = run_answering(&mut core, &audio, 0, Some(40 * 16_000));
        let checkpoint = checkpoint.expect("crashed");
        assert_eq!(checkpoint.vocabulary, None);
        let mut resumed = Core::resume(CoreConfig::default(), &checkpoint, before.clone());
        resumed.set_token_pieces(crate::synth::fake_pieces());
        // The host gives the list it has now, right after resume.
        resumed.set_vocabulary(word_list(&["worden"]));
        let next = checkpoint.next_segment_id;
        assert_eq!(resumed.vocabulary()[0].from_segment, next);
        run_answering(
            &mut resumed,
            &audio,
            checkpoint.resume_sample as usize,
            None,
        );
        let t = resumed.transcript();
        assert!(t.segments.iter().any(|s| s.id < next));
        for s in &t.segments {
            if s.id < next {
                assert!(!has(s, WORDEN), "segment {}", s.id);
            } else {
                assert!(!has(s, &["woorden."]), "segment {}", s.id);
            }
        }
        assert!(t
            .segments
            .iter()
            .any(|s| s.id < next && has(s, &["woorden."])));
        assert!(t.segments.iter().any(|s| s.id >= next && has(s, WORDEN)));
    }

    #[test]
    fn scoring_asked_for_keeps_the_old_word_list() {
        let audio = crate::synth::synthetic_audio(60, 3);
        let mut core = core_with_pieces(CoreConfig {
            vocabulary: word_list(&["worden"]),
            ..CoreConfig::default()
        });
        let mut finals = Vec::new();
        let mut held = None;
        let mut rest = Vec::new();
        let mut i = 0;
        while held.is_none() {
            assert!(i < audio.len(), "no scoring job");
            let end = (i + 320).min(audio.len());
            let mut queue: VecDeque<Output> = core.push_audio(&audio[i..end]).into();
            i = end;
            while let Some(o) = queue.pop_front() {
                match o {
                    Output::RunScoring { job } => {
                        held = Some(job);
                        rest = queue.drain(..).collect();
                    }
                    Output::RunAsr { job } => queue.extend(core.submit_asr(
                        job.job_id,
                        crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                    )),
                    Output::SegmentFinalized { segment } => finals.push(segment),
                    _ => {}
                }
            }
        }
        let held = held.expect("held");
        core.set_vocabulary(Vec::new());
        assert!(core.vocabulary().is_empty());

        let scores = held
            .candidates
            .iter()
            .map(|c| crate::synth::fake_scores(c, false))
            .collect();
        let outs = core.submit_scores(held.job_id, scores);
        let segment = outs
            .iter()
            .find_map(|o| match o {
                Output::SegmentFinalized { segment } if segment.id == held.segment_id => {
                    Some(segment.clone())
                }
                _ => None,
            })
            .expect("the held segment is final");
        assert!(has(&segment, WORDEN), "{:?}", segment_words(&segment));
        assert!(!has(&segment, &["woorden."]));

        // Everything after it goes without the list.
        let mut later = Vec::new();
        let mut scoring_jobs = answer_counting(&mut core, rest, &mut later);
        while i < audio.len() {
            let end = (i + 320).min(audio.len());
            let outs = core.push_audio(&audio[i..end]);
            i = end;
            scoring_jobs += answer_counting(&mut core, outs, &mut later);
        }
        let outs = core.finish();
        scoring_jobs += answer_counting(&mut core, outs, &mut later);
        assert_eq!(scoring_jobs, 0);
        assert_eq!(core.pending_jobs(), 0);
        assert!(!later.is_empty());
        assert!(later.iter().all(|s| s.id > held.segment_id));
        assert!(later.iter().any(|s| has(s, &["woorden."])));
        assert!(later.iter().all(|s| !has(s, WORDEN)));
    }

    #[test]
    fn the_same_word_list_again_changes_nothing() {
        let audio = crate::synth::synthetic_audio(60, 3);
        let mut core = core_with_pieces(CoreConfig::default());
        push_answering(&mut core, &audio, 0..30 * 16_000);
        let term = |alternatives: &[&str]| Term {
            text: "Notulist".into(),
            alternatives: alternatives.iter().map(|a| a.to_string()).collect(),
        };
        core.set_vocabulary(vec![
            term(&["b", "a", "a"]),
            word_list(&["worden"])[0].clone(),
        ]);
        let checkpoint = core.checkpoint();
        let vocabulary = core.vocabulary();
        assert_eq!(vocabulary.len(), 2);
        assert_eq!(vocabulary[0].term.alternatives, vec!["a", "b"]);
        for again in [
            vec![term(&["b", "a", "a"]), word_list(&["worden"])[0].clone()],
            vec![word_list(&["worden"])[0].clone(), term(&["a", "b"])],
            vec![
                term(&[" a", "b ", ""]),
                word_list(&["worden"])[0].clone(),
                term(&["a", "b"]),
            ],
        ] {
            core.set_vocabulary(again);
            assert_eq!(core.checkpoint(), checkpoint);
            assert_eq!(core.vocabulary(), vocabulary);
        }
        // Taken away and given back before any utterance used it: as if it stayed.
        core.set_vocabulary(vec![term(&["a", "b"])]);
        core.set_vocabulary(vec![term(&["a", "b"]), word_list(&["worden"])[0].clone()]);
        assert_eq!(core.checkpoint(), checkpoint);
    }

    #[test]
    fn final_jobs_answered_out_of_order_keep_one_boundary() {
        // Final passes only, so that two of them can be out at once.
        let cfg = CoreConfig {
            vocabulary: word_list(&["worden"]),
            live_interval_ms: 0,
            ..CoreConfig::default()
        };
        let notulist = vec![Term {
            text: "Notulist".into(),
            alternatives: vec!["woorden".into()],
        }];
        let audio = crate::synth::synthetic_audio(120, 7);
        let mut core = core_with_pieces(cfg.clone());
        let mut finals = Vec::new();
        push_answering(&mut core, &audio, 0..20 * 16_000);
        let mut out = Vec::new();
        let mut i = 20 * 16_000;
        while final_jobs(&out).len() < 2 {
            assert!(i < audio.len(), "two final jobs");
            let end = (i + 320).min(audio.len());
            out.extend(core.push_audio(&audio[i..end]));
            i = end;
        }
        let jobs = final_jobs(&out);
        let (n, n1) = (&jobs[0], &jobs[1]);
        assert_eq!(n1.segment_id, n.segment_id + 1);
        let answer =
            |job: &AsrJob| crate::synth::fake_asr(job.end_sample - job.context_start_sample);

        // N + 1 first, with its scores.
        let outs = core.submit_asr(n1.job_id, answer(n1));
        assert!(outs.iter().any(|o| matches!(o, Output::RunScoring { .. })));
        answer_counting(&mut core, outs, &mut finals);
        assert!(finals
            .iter()
            .any(|s| s.id == n1.segment_id && has(s, WORDEN)));

        core.set_vocabulary(notulist.clone());
        let vocabulary = core.vocabulary();
        assert_eq!(vocabulary.len(), 1);
        assert_eq!(vocabulary[0].from_segment, n.segment_id + 2);
        let checkpoint = core.checkpoint();
        assert_eq!(checkpoint.next_segment_id, n.segment_id);
        assert!(checkpoint.vocabulary.is_some());

        let outs = core.submit_asr(n.job_id, answer(n));
        answer_counting(&mut core, outs, &mut finals);
        run_answering(&mut core, &audio, i, None);
        let whole = core.transcript();
        for s in &whole.segments {
            if s.id < n.segment_id + 2 {
                assert!(!has(s, &["Notulist."]), "segment {}", s.id);
            } else {
                assert!(
                    !has(s, &["woorden."]) && !has(s, WORDEN),
                    "segment {}",
                    s.id
                );
            }
        }
        assert!(whole
            .segments
            .iter()
            .any(|s| s.id == n.segment_id && has(s, WORDEN)));
        assert!(whole.segments.iter().any(|s| has(s, &["Notulist."])));

        let checkpoint: Checkpoint =
            serde_json::from_str(&serde_json::to_string(&checkpoint).unwrap()).unwrap();
        let before: Vec<Segment> = whole
            .segments
            .iter()
            .filter(|s| s.id < checkpoint.next_segment_id)
            .cloned()
            .collect();
        let mut resumed = Core::resume(cfg, &checkpoint, before);
        resumed.set_token_pieces(crate::synth::fake_pieces());
        run_answering(
            &mut resumed,
            &audio,
            checkpoint.resume_sample as usize,
            None,
        );
        assert_eq!(resumed.transcript(), whole);
        assert_eq!(resumed.vocabulary(), core.vocabulary());
    }

    #[test]
    fn a_checkpoint_without_a_change_has_no_word_list() {
        let audio = crate::synth::synthetic_audio(60, 3);
        for cfg in [
            CoreConfig::default(),
            CoreConfig {
                vocabulary: word_list(&["worden"]),
                ..CoreConfig::default()
            },
        ] {
            let mut core = core_with_pieces(cfg.clone());
            push_answering(&mut core, &audio, 0..30 * 16_000);
            // The list it has already is no change.
            core.set_vocabulary(cfg.vocabulary.clone());
            let checkpoint = core.checkpoint();
            assert!(checkpoint.next_segment_id > 1);
            assert_eq!(checkpoint.vocabulary, None);
            assert!(!serde_json::to_string(&checkpoint)
                .unwrap()
                .contains("\"vocabulary\""));
        }
    }

    #[test]
    fn the_first_segment_of_each_word_survives_resume() {
        let audio = crate::synth::synthetic_audio(180, 7);
        let worden = word_list(&["worden"]);
        let change = Some((60 * 16_000, worden.as_slice()));
        let mut core = core_with_pieces(CoreConfig::default());
        run_answering_with(&mut core, &audio, 0, None, change);
        let mut crashed = core_with_pieces(CoreConfig::default());
        let (before, checkpoint) =
            run_answering_with(&mut crashed, &audio, 0, Some(150 * 16_000), change);
        let checkpoint = checkpoint.expect("crashed");
        assert_eq!(
            checkpoint.vocabulary.as_deref(),
            Some(core.vocabulary().as_slice())
        );
        let resumed = Core::resume(CoreConfig::default(), &checkpoint, before);
        assert_eq!(resumed.vocabulary(), core.vocabulary());
        assert!(resumed.vocabulary()[0].from_segment > 1);
    }

    #[test]
    fn a_term_given_back_after_a_checkpoint_keeps_its_place_after_resume() {
        // A term taken away, a checkpoint, then the term given back before any utterance used
        // the change: the resumed core must reopen it just as the uninterrupted one does.
        let audio = crate::synth::synthetic_audio(60, 3);
        let both = word_list(&["worden", "Notulist"]);
        let cfg = CoreConfig {
            vocabulary: both.clone(),
            ..CoreConfig::default()
        };
        let mut core = core_with_pieces(cfg.clone());
        push_answering(&mut core, &audio, 0..30 * 16_000);
        core.set_vocabulary(word_list(&["Notulist"]));
        let checkpoint = core.checkpoint();
        assert!(checkpoint.vocabulary.is_some());
        let checkpoint: Checkpoint =
            serde_json::from_str(&serde_json::to_string(&checkpoint).unwrap()).unwrap();
        let before: Vec<Segment> = core
            .transcript()
            .segments
            .into_iter()
            .filter(|s| s.id < checkpoint.next_segment_id)
            .collect();
        let mut resumed = Core::resume(cfg, &checkpoint, before);
        resumed.set_token_pieces(crate::synth::fake_pieces());

        core.set_vocabulary(both.clone());
        resumed.set_vocabulary(both);
        assert_eq!(core.vocabulary()[0].term.text, "worden");
        assert_eq!(resumed.vocabulary(), core.vocabulary());

        run_answering(&mut core, &audio, 30 * 16_000, None);
        run_answering(
            &mut resumed,
            &audio,
            checkpoint.resume_sample as usize,
            None,
        );
        assert_eq!(resumed.transcript(), core.transcript());
    }

    #[test]
    fn a_checkpoints_word_list_changes_only_with_the_list() {
        // The host writes the list on the first checkpoint line after a change only, so it must
        // not change as the recording moves past a removed term.
        let audio = crate::synth::synthetic_audio(120, 7);
        let mut core = core_with_pieces(CoreConfig {
            vocabulary: word_list(&["worden", "Notulist"]),
            ..CoreConfig::default()
        });
        push_answering(&mut core, &audio, 0..30 * 16_000);
        core.set_vocabulary(word_list(&["Notulist"]));
        let first = core.checkpoint();
        let list = first.vocabulary.clone().expect("changed");
        assert!(list.iter().any(|e| e.until_segment.is_some()));
        let mut i = 30 * 16_000;
        let mut finals = Vec::new();
        while i < audio.len() {
            let end = (i + 16_000).min(audio.len());
            let outs = core.push_audio(&audio[i..end]);
            i = end;
            drain(&mut core, outs, &audio, &mut finals);
            assert_eq!(core.checkpoint().vocabulary.as_ref(), Some(&list));
        }
        assert!(core.checkpoint().next_segment_id > first.next_segment_id + 1);
    }

    #[test]
    fn an_emptied_word_list_survives_resume() {
        let audio = crate::synth::synthetic_audio(180, 7);
        let worden = word_list(&["worden"]);
        let cfg = CoreConfig {
            vocabulary: worden.clone(),
            ..CoreConfig::default()
        };
        let empty: &[Term] = &[];
        let core = assert_resume_matches_with(
            cfg,
            &audio,
            &[40 * 16_000, 95 * 16_000, 150 * 16_000],
            Some((90 * 16_000, empty)),
        );
        assert!(core.vocabulary().is_empty());
        let checkpoint = core.checkpoint();
        assert!(checkpoint.vocabulary.is_some());
        let t = core.transcript();
        assert!(t.segments.iter().any(|s| has(s, WORDEN)));
        assert!(t.segments.iter().any(|s| has(s, &["woorden."])));
    }

    fn speaker_config() -> CoreConfig {
        CoreConfig {
            speakers: true,
            live_speakers: true,
            ..CoreConfig::default()
        }
    }

    #[test]
    fn resume_with_speakers_matches_an_uninterrupted_run() {
        let (audio, _) = crate::synth::synthetic_conversation(180, 5, 3);
        assert_resume_matches(
            speaker_config(),
            &audio,
            &[40 * 16_000, 95 * 16_000, 150 * 16_000],
        );
    }

    /// Share of words whose speaker matches the truth, under the best one-to-one mapping.
    fn speaker_agreement(t: &Transcript, truth: &[SpeakerTurn]) -> f64 {
        let words: Vec<(&Word, Option<u32>)> = t
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .flat_map(|s| s.words.iter().map(move |w| (w, s.speaker)))
            .collect();
        let ids: Vec<u32> = t.speakers.iter().map(|s| s.id).collect();
        let true_ids: Vec<u32> = {
            let mut v: Vec<u32> = truth.iter().map(|t| t.speaker).collect();
            v.sort_unstable();
            v.dedup();
            v
        };
        let mut counts = vec![vec![0.0; true_ids.len()]; ids.len()];
        for (w, s) in &words {
            let (Some(s), Some(r)) = (s, speakers::speaker_at(truth, w.start, w.end)) else {
                continue;
            };
            let i = ids.iter().position(|x| x == s).unwrap();
            let j = true_ids.iter().position(|x| *x == r).unwrap();
            counts[i][j] += 1.0;
        }
        let m = speakers::max_weight_matching(&counts);
        let hits: f64 = m
            .iter()
            .enumerate()
            .filter_map(|(i, j)| j.map(|j| counts[i][j]))
            .sum();
        hits / words.len() as f64
    }

    #[test]
    fn imported_audio_gets_its_speakers_at_the_end() {
        let (audio, truth) = crate::synth::synthetic_conversation(300, 3, 3);
        let cfg = CoreConfig {
            speakers: true,
            ..CoreConfig::default()
        };
        let mut core = Core::new(cfg);
        let mut finals = Vec::new();
        for chunk in audio.chunks(16_000) {
            let outs = core.push_audio(chunk);
            drain(&mut core, outs, &audio, &mut finals);
        }
        // Utterances are final without speakers; the speakers come with the last answer.
        assert!(finals
            .iter()
            .flat_map(|s| &s.sentences)
            .all(|s| s.speaker.is_none()));
        let outs = core.finish();
        assert!(outs
            .iter()
            .any(|o| matches!(o, Output::RunDiarization { .. })));
        assert!(drain(&mut core, outs, &audio, &mut finals));
        assert_eq!(core.pending_jobs(), 0);
        let t = core.transcript();
        assert_eq!(
            t.speakers.iter().map(|s| s.id).collect::<Vec<_>>(),
            vec![1, 2, 3]
        );
        assert!(t
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .all(|s| s.speaker.is_some()));
        let agreement = speaker_agreement(&t, &truth);
        assert!(agreement > 0.95, "agreement {agreement}");
        // The first voice heard is speaker 1.
        assert_eq!(t.segments[0].sentences[0].speaker, Some(1));
    }

    #[test]
    fn live_labels_follow_voices_and_keep_their_numbers() {
        let (audio, truth) = crate::synth::synthetic_conversation(300, 11, 4);
        let mut core = Core::new(speaker_config());
        let mut finals = Vec::new();
        for chunk in audio.chunks(320) {
            let outs = core.push_audio(chunk);
            assert!(!outs
                .iter()
                .any(|o| matches!(o, Output::RunDiarization { .. })));
            drain(&mut core, outs, &audio, &mut finals);
        }
        // Every final utterance arrived with live speakers.
        assert!(finals
            .iter()
            .flat_map(|s| &s.sentences)
            .all(|s| s.speaker.is_some()));
        let live = core.transcript();
        assert_eq!(live.speakers.len(), 4);
        let live_agreement = speaker_agreement(&live, &truth);
        assert!(live_agreement > 0.9, "live agreement {live_agreement}");

        let outs = core.finish();
        assert!(drain(&mut core, outs, &audio, &mut finals));
        let fin = core.transcript();
        assert!(speaker_agreement(&fin, &truth) > 0.95);
        // Each live label became one final speaker: the final pass refines the labels, it does
        // not reshuffle them. (The numbers may change: they follow who speaks first.)
        let label = |t: &Transcript| -> Vec<Option<u32>> {
            t.segments
                .iter()
                .flat_map(|s| &s.sentences)
                .flat_map(|s| s.words.iter().map(move |_| s.speaker))
                .collect()
        };
        let (a, b) = (label(&live), label(&fin));
        let mut pairs: HashMap<(Option<u32>, Option<u32>), usize> = HashMap::new();
        for pair in a.iter().copied().zip(b.iter().copied()) {
            *pairs.entry(pair).or_default() += 1;
        }
        let mut best: HashMap<Option<u32>, usize> = HashMap::new();
        for ((l, _), n) in &pairs {
            let e = best.entry(*l).or_default();
            *e = (*e).max(*n);
        }
        let same: usize = best.values().sum();
        assert!(
            same as f64 / a.len() as f64 > 0.9,
            "kept {same} of {}",
            a.len()
        );
        assert_eq!(first_appearances(&fin), [1, 2, 3, 4]);
    }

    /// Speaker numbers in the order they first appear in the transcript.
    fn first_appearances(t: &Transcript) -> Vec<u32> {
        let mut seen: Vec<u32> = Vec::new();
        for s in t.segments.iter().flat_map(|s| &s.sentences) {
            if let Some(id) = s.speaker.filter(|id| !seen.contains(id)) {
                seen.push(id);
            }
        }
        seen
    }

    #[test]
    fn speakers_are_numbered_by_first_appearance_after_the_final_pass() {
        let (audio, _) = crate::synth::synthetic_conversation(120, 5, 3);
        let mut core = Core::new(speaker_config());
        let mut finals = Vec::new();
        for chunk in audio.chunks(320) {
            let outs = core.push_audio(chunk);
            drain(&mut core, outs, &audio, &mut finals);
        }
        let live = core.transcript();
        assert_eq!(
            live.speakers.iter().map(|s| s.id).collect::<Vec<_>>(),
            [1, 2, 3]
        );
        let live_at = |t: f64| {
            live.segments
                .iter()
                .flat_map(|s| &s.sentences)
                .find(|s| s.start <= t && t <= s.end)
                .and_then(|s| s.speaker)
        };
        // The final pass hears "Spreker 2" as "Spreker 1": number 2 is gone.
        let clusters = crate::synth::fake_diarization(&audio);
        let cluster_of = |label: u32| {
            clusters
                .iter()
                .find(|t| live_at((t.start + t.end) / 2.0) == Some(label))
                .map(|t| t.speaker)
                .expect("speaks")
        };
        let (one, two) = (cluster_of(1), cluster_of(2));
        let merge = move |turns: Vec<SpeakerTurn>| {
            turns
                .into_iter()
                .map(|t| SpeakerTurn {
                    speaker: if t.speaker == two { one } else { t.speaker },
                    ..t
                })
                .collect()
        };
        let outs = core.finish();
        assert!(drain_with(
            &mut core,
            outs,
            &audio,
            &mut finals,
            &merge,
            false
        ));
        let fin = core.transcript();
        assert_eq!(
            fin.speakers.iter().map(|s| s.id).collect::<Vec<_>>(),
            [1, 2]
        );
        assert_eq!(first_appearances(&fin), [1, 2]);
        // "Spreker 3" is now "Spreker 2".
        let three = live
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .find(|s| s.speaker == Some(3));
        let three = three.expect("Spreker 3 speaks");
        let now = fin
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .find(|s| s.start <= three.start + 0.01 && three.start + 0.01 <= s.end)
            .and_then(|s| s.speaker);
        assert_eq!(now, Some(2));
    }

    #[test]
    fn embeddings_answered_out_of_order_are_applied_in_order() {
        let (audio, _) = crate::synth::synthetic_conversation(60, 2, 2);
        let mut core = Core::new(speaker_config());
        let mut embed_jobs = Vec::new();
        let mut finals = Vec::new();
        let mut queue: std::collections::VecDeque<Output> = std::collections::VecDeque::new();
        for chunk in audio.chunks(16_000) {
            queue.extend(core.push_audio(chunk));
        }
        queue.extend(core.finish());
        while let Some(o) = queue.pop_front() {
            match o {
                Output::RunAsr { job } => queue.extend(core.submit_asr(
                    job.job_id,
                    crate::synth::fake_asr(job.end_sample - job.context_start_sample),
                )),
                Output::RunEmbedding { job } => embed_jobs.push(job),
                Output::SegmentFinalized { segment } => finals.push(segment.id),
                _ => {}
            }
        }
        assert!(embed_jobs.len() > 3);
        assert!(finals.is_empty());
        let before = core.checkpoint();
        // Answer the last one first: nothing becomes final until the first is answered.
        let last = embed_jobs.pop().unwrap();
        let w = |j: &EmbedJob| -> Vec<Vec<f32>> {
            j.windows
                .iter()
                .map(|w| {
                    crate::synth::fake_embedding(
                        &audio[w.start_sample as usize..w.end_sample as usize],
                    )
                })
                .collect()
        };
        assert!(core.submit_embedding(last.job_id, w(&last)).is_empty());
        assert_eq!(core.checkpoint(), before);
        for job in embed_jobs {
            for o in core.submit_embedding(job.job_id, w(&job)) {
                if let Output::SegmentFinalized { segment } = o {
                    finals.push(segment.id);
                }
            }
        }
        let mut sorted = finals.clone();
        sorted.sort_unstable();
        assert_eq!(finals, sorted);
        assert_eq!(finals.last(), Some(&last.segment_id));
    }

    #[test]
    fn live_config_uses_vad_and_live_text() {
        let cfg = CoreConfig::live();
        assert_eq!(cfg.segmenter, Segmenter::Vad);
        assert!(cfg.live_interval_ms > 0 && cfg.live_window_ms > 0);
    }

    #[test]
    fn live_then_final_and_stale_live_dropped() {
        let mut audio = tone(0.2, 0.0);
        audio.extend(tone(5.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        let mut core = Core::new(CoreConfig::default());
        let res = |w: &str| AsrResult {
            kind: TokenKind::SentencePiece,
            tokens: vec![
                Token {
                    text: format!("▁{w}"),
                    start: 0.1,
                    end: 0.4,
                    confidence: 0.9,
                },
                Token {
                    text: "jes.".into(),
                    start: 0.4,
                    end: 0.6,
                    confidence: 0.8,
                },
            ],
        };
        // Answer the first live job as soon as it is asked for; leave the second one waiting.
        let (mut live, mut outs) = (Vec::new(), Vec::new());
        for chunk in audio.chunks(320) {
            for o in core.push_audio(chunk) {
                if let Output::RunAsr { job } = &o {
                    if job.pass == Pass::Live {
                        if live.is_empty() {
                            let ev = core.submit_asr(job.job_id, res("hal"));
                            assert!(
                                matches!(&ev[0], Output::SegmentUpdated { segment } if segment.status == SegmentStatus::Volatile)
                            );
                        }
                        live.push(job.clone());
                    }
                }
                outs.push(o);
            }
        }
        outs.extend(core.finish());
        assert_eq!(live.len(), 2);
        let fin = final_jobs(&outs).remove(0);
        let ev = core.submit_asr(fin.job_id, res("hal"));
        let Output::SegmentFinalized { segment } = &ev[0] else {
            panic!()
        };
        assert_eq!(segment.sentences[0].text, "haljes.");
        assert!(
            (segment.sentences[0].start - (samples_to_secs(fin.context_start_sample) + 0.1)).abs()
                < 1e-9
        );
        // the second live job answers after the final one: ignored
        assert!(core.submit_asr(live[1].job_id, res("x")).is_empty());
        assert_eq!(core.pending_jobs(), 0);
    }
}
