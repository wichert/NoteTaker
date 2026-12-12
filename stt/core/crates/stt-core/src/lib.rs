//! Minimal sans-IO speech-to-text pipeline core (spike).
//!
//! The core owns no threads, no clock, no files and no models. The host:
//! 1. feeds 16 kHz mono audio with [`Core::push_audio`],
//! 2. runs every [`Output::RunAsr`] work item on its own ASR engine, slicing the
//!    requested sample range from its own recording store,
//! 3. hands the engine output back with [`Core::submit_asr`],
//! 4. shows the [`Output::SegmentUpdated`] / [`Output::SegmentFinalized`] events.
//!
//! The utterance segmenter in this spike is energy based. The real design runs
//! Silero VAD as a host work item; the state machine around it stays the same.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

#[cfg(feature = "uniffi")]
uniffi::setup_scaffolding!();

#[cfg(feature = "uniffi")]
mod ffi;
pub mod synth;
pub mod text;

/// Sample rate of all audio the core sees.
pub const SAMPLE_RATE: u32 = 16_000;

fn ms_to_samples(ms: u32) -> u64 {
    ms as u64 * SAMPLE_RATE as u64 / 1000
}

fn samples_to_secs(s: u64) -> f64 {
    s as f64 / SAMPLE_RATE as f64
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct CoreConfig {
    /// Analysis frame length in samples (480 = 30 ms).
    pub frame_samples: u32,
    /// Absolute RMS below which a frame is never speech.
    pub min_rms: f32,
    /// A frame is speech when its RMS exceeds the noise floor times this ratio.
    pub speech_ratio: f32,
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
    pub live_interval_ms: u32,
    /// Vocabulary terms passed along with every ASR work item.
    pub hotwords: Vec<String>,
}

impl Default for CoreConfig {
    fn default() -> Self {
        CoreConfig {
            frame_samples: 480,
            min_rms: 0.0005,
            speech_ratio: 3.0,
            min_silence_ms: 600,
            min_speech_ms: 250,
            max_utterance_ms: 25_000,
            pre_roll_ms: 200,
            post_roll_ms: 400,
            left_context_ms: 4_000,
            live_interval_ms: 2_000,
            hotwords: Vec::new(),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum Pass {
    /// Fast provisional transcription of an utterance that is still open.
    Live,
    /// Accurate transcription of a closed utterance.
    Final,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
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
}

/// The replay unit: seek to `start`, stop at `end`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Sentence {
    pub start: f64,
    pub end: f64,
    pub text: String,
    pub words: Vec<Word>,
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

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(tag = "type")]
pub enum Output {
    RunAsr {
        job: AsrJob,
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
}

struct OpenUtterance {
    id: u64,
    start: u64,
    last_speech_end: u64,
    speech_samples: u64,
    last_live_at: u64,
    announced: bool,
    /// (frame start, rms) of every frame since `start`, for choosing a cut point.
    frames: Vec<(u64, f32)>,
}

struct PendingJob {
    segment_id: u64,
    pass: Pass,
    context_start_sample: u64,
    /// Words whose midpoint lies before this belong to the previous segment.
    keep_from_sample: u64,
    start_sample: u64,
    end_sample: u64,
}

/// The sans-IO pipeline state machine.
pub struct Core {
    cfg: CoreConfig,
    /// Samples consumed so far (frame aligned).
    pos: u64,
    carry: Vec<f32>,
    noise: f32,
    utt: Option<OpenUtterance>,
    next_segment: u64,
    next_job: u64,
    jobs: HashMap<u64, PendingJob>,
    finalized: HashSet<u64>,
    /// End of the last closed utterance (for splitting context words).
    last_closed_end: Option<u64>,
}

impl Core {
    pub fn new(cfg: CoreConfig) -> Self {
        Core {
            cfg,
            pos: 0,
            carry: Vec::new(),
            noise: 0.0,
            utt: None,
            next_segment: 1,
            next_job: 1,
            jobs: HashMap::new(),
            finalized: HashSet::new(),
            last_closed_end: None,
        }
    }

    pub fn config(&self) -> &CoreConfig {
        &self.cfg
    }

    /// Feed audio (16 kHz mono f32). Returns work items and events.
    pub fn push_audio(&mut self, samples: &[f32]) -> Vec<Output> {
        let mut out = Vec::new();
        let fs = self.cfg.frame_samples as usize;
        let mut rest = samples;
        if !self.carry.is_empty() {
            let need = fs - self.carry.len();
            let take = need.min(rest.len());
            self.carry.extend_from_slice(&rest[..take]);
            rest = &rest[take..];
            if self.carry.len() == fs {
                let rms = rms(&self.carry);
                self.carry.clear();
                self.frame(rms, &mut out);
            }
        }
        let mut chunks = rest.chunks_exact(fs);
        for frame in &mut chunks {
            self.frame(rms(frame), &mut out);
        }
        self.carry.extend_from_slice(chunks.remainder());
        out
    }

    /// End of input: close the open utterance.
    pub fn finish(&mut self) -> Vec<Output> {
        let mut out = Vec::new();
        if let Some(u) = self.utt.take() {
            let end = (u.last_speech_end + ms_to_samples(self.cfg.post_roll_ms)).min(self.pos);
            self.close(u, end, &mut out);
        }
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
        let seg_start = samples_to_secs(job.start_sample);
        let keep_from = samples_to_secs(job.keep_from_sample);
        let mut words = match result.kind {
            TokenKind::Word => text::words_from_word_tokens(&result.tokens),
            TokenKind::SentencePiece => text::words_from_sentencepiece(&result.tokens),
        };
        for w in &mut words {
            w.start += offset;
            w.end += offset;
        }
        // Words in the left context belong to the previous segment.
        words.retain(|w| (w.start + w.end) / 2.0 >= keep_from);
        let segment = Segment {
            id: job.segment_id,
            start: seg_start,
            end: samples_to_secs(job.end_sample),
            status: match job.pass {
                Pass::Live => SegmentStatus::Volatile,
                Pass::Final => SegmentStatus::Final,
            },
            sentences: text::build_sentences(words),
        };
        match job.pass {
            Pass::Final => {
                self.finalized.insert(job.segment_id);
                vec![Output::SegmentFinalized { segment }]
            }
            Pass::Live => vec![Output::SegmentUpdated { segment }],
        }
    }

    /// Number of work items handed out and not yet answered.
    pub fn pending_jobs(&self) -> usize {
        self.jobs.len()
    }

    fn frame(&mut self, rms: f32, out: &mut Vec<Output>) {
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

        let Some(mut u) = self.utt.take() else {
            if speech {
                let id = self.next_segment;
                self.next_segment += 1;
                self.utt = Some(OpenUtterance {
                    id,
                    start: start.saturating_sub(ms_to_samples(self.cfg.pre_roll_ms)),
                    last_speech_end: end,
                    speech_samples: fs,
                    last_live_at: end,
                    announced: false,
                    frames: vec![(start, rms)],
                });
            }
            return;
        };

        u.frames.push((start, rms));
        if speech {
            u.last_speech_end = end;
            u.speech_samples += fs;
        }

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
                .filter(|(s, _)| *s >= window_start)
                .min_by(|a, b| a.1.total_cmp(&b.1))
                .map(|(s, _)| *s + fs / 2)
                .unwrap_or(end);
            let tail: Vec<(u64, f32)> = u
                .frames
                .iter()
                .copied()
                .filter(|(s, _)| *s >= cut)
                .collect();
            let tail_speech = tail.len() as u64 * fs;
            let id = self.next_segment;
            self.next_segment += 1;
            self.close(u, cut, out);
            self.utt = Some(OpenUtterance {
                id,
                start: cut,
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
        {
            u.last_live_at = end;
            u.announced = true;
            out.push(self.job(u.id, Pass::Live, u.start, end));
        }
        self.utt = Some(u);
    }

    fn close(&mut self, u: OpenUtterance, end: u64, out: &mut Vec<Output>) {
        if u.speech_samples >= ms_to_samples(self.cfg.min_speech_ms) {
            out.push(self.job(u.id, Pass::Final, u.start, end));
            self.last_closed_end = Some(end);
        } else if u.announced {
            out.push(Output::SegmentRemoved { segment_id: u.id });
        }
    }

    fn job(&mut self, segment_id: u64, pass: Pass, start_sample: u64, end_sample: u64) -> Output {
        let job_id = self.next_job;
        self.next_job += 1;
        let context_start_sample = match pass {
            Pass::Final => start_sample.saturating_sub(ms_to_samples(self.cfg.left_context_ms)),
            Pass::Live => start_sample,
        };
        // Split context words from this segment's words halfway through the silence
        // between the previous segment and this one; word times can be off by a frame or two.
        let keep_from_sample = match (pass, self.last_closed_end) {
            (Pass::Final, Some(prev_end)) if prev_end <= start_sample => {
                (prev_end + start_sample) / 2
            }
            (Pass::Final, Some(_)) => start_sample,
            _ => 0,
        };
        self.jobs.insert(
            job_id,
            PendingJob {
                segment_id,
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
        let mut cfg = CoreConfig::default();
        cfg.live_interval_ms = 0;
        let mut core = Core::new(cfg);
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

    #[test]
    fn live_then_final_and_stale_live_dropped() {
        let mut audio = tone(0.2, 0.0);
        audio.extend(tone(5.0, 0.2));
        audio.extend(tone(1.0, 0.0));
        let mut core = Core::new(CoreConfig::default());
        let outs = run(&mut core, &audio);
        let live: Vec<_> = outs
            .iter()
            .filter_map(|o| match o {
                Output::RunAsr { job } if job.pass == Pass::Live => Some(job.clone()),
                _ => None,
            })
            .collect();
        assert_eq!(live.len(), 2);
        let fin = final_jobs(&outs).remove(0);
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
        let ev = core.submit_asr(live[0].job_id, res("hal"));
        assert!(
            matches!(&ev[0], Output::SegmentUpdated { segment } if segment.status == SegmentStatus::Volatile)
        );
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
