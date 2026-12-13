//! Native host for the spike.
//!
//!   stt-eval roundtrip [--minutes 60] [--no-live]
//!   stt-eval fleurs --tsv T --audio-dir D --model-dir M --out O [--limit N] [--direct]
//!   stt-eval concat --tsv T --audio-dir D --model-dir M --out O [--limit N] [--live] [--gap 1.0]

use std::time::{Duration, Instant};
use stt_core::{AsrResult, Core, CoreConfig, Output, Segment};

#[cfg(feature = "parakeet")]
mod engine;

pub fn opt<'a>(args: &'a [String], name: &str) -> Option<&'a str> {
    args.iter()
        .position(|a| a == name)
        .and_then(|i| args.get(i + 1))
        .map(|s| s.as_str())
}

pub fn flag(args: &[String], name: &str) -> bool {
    args.iter().any(|a| a == name)
}

/// What a host collects while driving the core.
#[derive(Default)]
pub struct Driver {
    pub jobs: u64,
    pub live_jobs: u64,
    pub updates: u64,
    pub finals: Vec<Segment>,
    pub removed: u64,
    pub engine_time: Duration,
    pub core_time: Duration,
}

impl Driver {
    /// Run every work item in `outs` with `engine` and feed the results back.
    pub fn handle(
        &mut self,
        core: &mut Core,
        outs: Vec<Output>,
        engine: &mut dyn FnMut(&stt_core::AsrJob) -> anyhow::Result<AsrResult>,
    ) -> anyhow::Result<()> {
        let mut queue = outs;
        while let Some(o) = queue.pop() {
            match o {
                Output::RunAsr { job } => {
                    self.jobs += 1;
                    if job.pass == stt_core::Pass::Live {
                        self.live_jobs += 1;
                    }
                    let t = Instant::now();
                    let res = engine(&job)?;
                    self.engine_time += t.elapsed();
                    let t = Instant::now();
                    queue.extend(core.submit_asr(job.job_id, res));
                    self.core_time += t.elapsed();
                }
                Output::SegmentUpdated { .. } => self.updates += 1,
                Output::SegmentFinalized { segment } => self.finals.push(segment),
                Output::SegmentRemoved { .. } => self.removed += 1,
                Output::RunVad { .. } => unreachable!("stt-eval uses the energy segmenter"),
                Output::RunEmbedding { .. } | Output::RunDiarization { .. } => {
                    unreachable!("stt-eval runs without speakers")
                }
                Output::RunScoring { .. } => unreachable!("stt-eval runs without a word list"),
                Output::SpeakersUpdated => {}
            }
        }
        Ok(())
    }

    /// Push audio in 20 ms chunks, then finish.
    pub fn run(
        &mut self,
        core: &mut Core,
        audio: &[f32],
        engine: &mut dyn FnMut(&stt_core::AsrJob) -> anyhow::Result<AsrResult>,
    ) -> anyhow::Result<u64> {
        let mut pushes = 0;
        for chunk in audio.chunks(320) {
            let t = Instant::now();
            let outs = core.push_audio(chunk);
            self.core_time += t.elapsed();
            pushes += 1;
            self.handle(core, outs, engine)?;
        }
        let t = Instant::now();
        let outs = core.finish();
        self.core_time += t.elapsed();
        self.handle(core, outs, engine)?;
        self.finals.sort_by_key(|s| s.id);
        Ok(pushes)
    }

    pub fn text(&self) -> String {
        self.finals
            .iter()
            .flat_map(|s| s.sentences.iter().map(|x| x.text.as_str()))
            .collect::<Vec<_>>()
            .join(" ")
    }
}

fn roundtrip(args: &[String]) -> anyhow::Result<()> {
    let minutes: u32 = opt(args, "--minutes").unwrap_or("60").parse()?;
    let mut cfg = CoreConfig::default();
    if flag(args, "--no-live") {
        cfg.live_interval_ms = 0;
    }
    let audio = stt_core::synth::synthetic_audio(minutes * 60, 42);
    let mut core = Core::new(cfg);
    let mut d = Driver::default();
    let t0 = Instant::now();
    let pushes = d.run(&mut core, &audio, &mut |job| {
        // The engine sees the slice from the context start, like a real engine does.
        Ok(stt_core::synth::fake_asr(
            job.end_sample - job.context_start_sample,
        ))
    })?;
    let total = t0.elapsed();
    let words: usize = d
        .finals
        .iter()
        .flat_map(|s| &s.sentences)
        .map(|s| s.words.len())
        .sum();
    println!(
        "{}",
        serde_json::json!({
            "host": "rust-native",
            "audio_minutes": minutes,
            "pushes": pushes,
            "jobs": d.jobs,
            "live_jobs": d.live_jobs,
            "final_segments": d.finals.len(),
            "words": words,
            "total_ms": total.as_secs_f64() * 1e3,
            "us_per_push": total.as_secs_f64() * 1e6 / pushes as f64,
        })
    );
    Ok(())
}

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("roundtrip") => roundtrip(&args[2..]),
        #[cfg(feature = "parakeet")]
        Some("fleurs") => engine::fleurs(&args[2..]),
        #[cfg(feature = "parakeet")]
        Some("concat") => engine::concat(&args[2..]),
        _ => {
            eprintln!("usage: stt-eval roundtrip|fleurs|concat ... (fleurs/concat need --features parakeet)");
            std::process::exit(2)
        }
    }
}
