//! Deterministic test inputs, so every host (Rust, Swift, JS) benchmarks the same thing.

use crate::{
    AsrResult, ScoreCandidate, SequenceScores, SpeakerTurn, Token, TokenKind, SAMPLE_RATE,
};

struct XorShift(u64);

impl XorShift {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }
    /// Uniform in [0, 1).
    fn unit(&mut self) -> f32 {
        (self.next() >> 40) as f32 / (1u64 << 24) as f32
    }
}

/// Speech-like audio: noise bursts of 0.5–8 s separated by 0.3–1.5 s of near silence.
pub fn synthetic_audio(seconds: u32, seed: u64) -> Vec<f32> {
    let total = seconds as usize * SAMPLE_RATE as usize;
    let mut rng = XorShift(seed.max(1));
    let mut out = Vec::with_capacity(total);
    let mut speech = false;
    while out.len() < total {
        let (lo, hi, amp) = if speech {
            (0.5, 8.0, 0.1)
        } else {
            (0.3, 1.5, 0.0005)
        };
        let len = ((lo + (hi - lo) * rng.unit()) * SAMPLE_RATE as f32) as usize;
        for _ in 0..len.min(total - out.len()) {
            out.push(amp * (2.0 * rng.unit() - 1.0));
        }
        speech = !speech;
    }
    out
}

/// A stand-in ASR engine: three SentencePiece tokens per second of audio.
pub fn fake_asr(num_samples: u64) -> AsrResult {
    let secs = num_samples as f64 / SAMPLE_RATE as f64;
    let n = (secs * 3.0).ceil() as usize;
    let step = secs / n.max(1) as f64;
    let tokens = (0..n)
        .map(|i| Token {
            text: if i % 2 == 0 {
                "▁woord".to_string()
            } else {
                "en.".to_string()
            },
            start: i as f64 * step,
            end: (i + 1) as f64 * step,
            confidence: 0.9,
        })
        .collect();
    AsrResult {
        kind: TokenKind::SentencePiece,
        tokens,
    }
}

/// Token pieces for [`fake_asr`]'s words and a few more, for word-list tests: the letters, the
/// fake words' tokens, and the pieces of "worden".
pub fn fake_pieces() -> Vec<String> {
    let mut pieces: Vec<String> = [
        "<unk>", " woord", "en.", " ", ".", " w", "or", " wor", "de", "den", " worden",
    ]
    .iter()
    .map(|s| s.to_string())
    .collect();
    pieces.extend(('a'..='z').chain('A'..='Z').map(String::from));
    pieces
}

/// A stand-in for the host's scoring: every token fits anywhere for the preferred sequences
/// (log-probability 0), and costs 10 per token for the others. With `prefer_written` the words
/// that were written win; otherwise the word-list terms do.
pub fn fake_scores(candidate: &ScoreCandidate, prefer_written: bool) -> Vec<SequenceScores> {
    let frames = (candidate.end_sample - candidate.start_sample).div_ceil(1_280) as usize;
    candidate
        .sequences
        .iter()
        .enumerate()
        .map(|(i, seq)| {
            let width = seq.len() + 1;
            let emit = if (i == 0) == prefer_written {
                0.0
            } else {
                -10.0
            };
            SequenceScores {
                emit: vec![emit; frames * width],
                blank: vec![0.0; frames * width],
            }
        })
        .collect()
}

/// Loudness of synthetic speaker `k` (uniform noise amplitude); [`fake_embedding`] tells them
/// apart by it.
fn speaker_amp(k: u32) -> f32 {
    0.06 + 0.04 * k as f32
}

/// Like [`synthetic_audio`], with each burst spoken by one of `speakers` voices (told apart by
/// loudness). Also returns the true turns.
pub fn synthetic_conversation(
    seconds: u32,
    seed: u64,
    speakers: u32,
) -> (Vec<f32>, Vec<SpeakerTurn>) {
    let total = seconds as usize * SAMPLE_RATE as usize;
    let mut rng = XorShift(seed.max(1));
    let mut out = Vec::with_capacity(total);
    let mut turns = Vec::new();
    let mut speaker = 0;
    let mut speech = false;
    while out.len() < total {
        let (lo, hi) = if speech { (1.0, 8.0) } else { (0.3, 1.5) };
        let len = ((lo + (hi - lo) * rng.unit()) * SAMPLE_RATE as f32) as usize;
        let len = len.min(total - out.len());
        if speech {
            // Usually someone else's turn, sometimes the same speaker goes on.
            if rng.unit() < 0.7 {
                speaker = (speaker + 1 + (rng.next() % (speakers.max(2) as u64 - 1)) as u32)
                    % speakers.max(1);
            }
            let amp = speaker_amp(speaker);
            let start = out.len();
            for _ in 0..len {
                out.push(amp * (2.0 * rng.unit() - 1.0));
            }
            turns.push(SpeakerTurn {
                start: start as f64 / SAMPLE_RATE as f64,
                end: out.len() as f64 / SAMPLE_RATE as f64,
                speaker: speaker + 1,
            });
        } else {
            for _ in 0..len {
                out.push(0.0005 * (2.0 * rng.unit() - 1.0));
            }
        }
        speech = !speech;
    }
    (out, turns)
}

/// The synthetic voice of the loud part of `samples`, as an 8-dimensional embedding; empty
/// when there is no voice. A stand-in for a speaker embedding model.
pub fn fake_embedding(samples: &[f32]) -> Vec<f32> {
    let loud: Vec<f32> = samples
        .chunks(480)
        .map(|c| (c.iter().map(|x| x * x).sum::<f32>() / c.len() as f32).sqrt())
        .filter(|r| *r > 0.01)
        .collect();
    if loud.is_empty() {
        return Vec::new();
    }
    let rms = loud.iter().sum::<f32>() / loud.len() as f32;
    let amp = rms * 3f32.sqrt();
    let k = ((amp - speaker_amp(0)) / 0.04).round().clamp(0.0, 7.0) as usize;
    let mut v = vec![0.05; 8];
    v[k] = 1.0;
    v
}

/// Who speaks when in synthetic audio, from [`fake_embedding`] on half-second steps. A stand-in
/// for a diarization model; speaker numbers are arbitrary.
pub fn fake_diarization(samples: &[f32]) -> Vec<SpeakerTurn> {
    let step = SAMPLE_RATE as usize / 2;
    let mut turns: Vec<SpeakerTurn> = Vec::new();
    for (i, chunk) in samples.chunks(step).enumerate() {
        let e = fake_embedding(chunk);
        let Some(k) = e.iter().position(|x| *x == 1.0) else {
            continue;
        };
        let speaker = 100 + k as u32; // the host's own numbers
        let start = (i * step) as f64 / SAMPLE_RATE as f64;
        let end = (i * step + chunk.len()) as f64 / SAMPLE_RATE as f64;
        match turns.last_mut() {
            Some(t) if t.speaker == speaker && (start - t.end).abs() < 1e-9 => t.end = end,
            _ => turns.push(SpeakerTurn {
                start,
                end,
                speaker,
            }),
        }
    }
    turns
}
