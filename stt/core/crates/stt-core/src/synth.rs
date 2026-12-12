//! Deterministic test inputs, so every host (Rust, Swift, JS) benchmarks the same thing.

use crate::{AsrResult, Token, TokenKind, SAMPLE_RATE};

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
