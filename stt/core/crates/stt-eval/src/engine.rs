//! Parakeet TDT v3 (ONNX, via parakeet-rs) as an stt-core engine, on Dutch FLEURS.

use crate::{flag, opt, Driver};
use anyhow::{bail, Context, Result};
use parakeet_rs::{ParakeetTDT, TimestampMode, Transcriber};
use std::io::Write;
use std::path::Path;
use std::time::Instant;
use stt_core::{AsrJob, AsrResult, Core, CoreConfig, Token, TokenKind};

pub struct Row {
    pub file: String,
    pub raw: String,
    pub norm: String,
}

pub fn read_tsv(path: &str, limit: Option<usize>) -> Result<Vec<Row>> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {path}"))?;
    let rows = text
        .lines()
        .filter_map(|l| {
            let c: Vec<&str> = l.split('\t').collect();
            (c.len() >= 4).then(|| Row {
                file: c[1].into(),
                raw: c[2].into(),
                norm: c[3].into(),
            })
        })
        .take(limit.unwrap_or(usize::MAX))
        .collect();
    Ok(rows)
}

pub fn read_wav(path: &Path) -> Result<Vec<f32>> {
    let mut r =
        hound::WavReader::open(path).with_context(|| format!("opening {}", path.display()))?;
    let spec = r.spec();
    if spec.sample_rate != 16_000 || spec.channels != 1 {
        bail!(
            "{}: expected 16 kHz mono, got {} Hz × {}",
            path.display(),
            spec.sample_rate,
            spec.channels
        );
    }
    Ok(match spec.sample_format {
        hound::SampleFormat::Float => r.samples::<f32>().collect::<Result<_, _>>()?,
        hound::SampleFormat::Int => {
            let scale = (1u64 << (spec.bits_per_sample - 1)) as f32;
            r.samples::<i32>()
                .map(|s| s.map(|v| v as f32 / scale))
                .collect::<Result<_, _>>()?
        }
    })
}

pub struct Engine {
    model: ParakeetTDT,
    hotwords: Vec<String>,
}

impl Engine {
    pub fn load(dir: &str) -> Result<Self> {
        // CPU execution provider: parakeet-rs notes its CoreML EP is slower than CPU for
        // Parakeet (dynamic shapes), so the Apple path uses FluidAudio's Core ML models instead.
        let env = parakeet_rs::ort::init()
            .build()
            .context("creating ONNX Runtime environment")?;
        let mut cfg = parakeet_rs::ExecutionConfig::new().with_environment(env);
        if let Ok(n) = std::env::var("STT_THREADS") {
            cfg = cfg.with_intra_threads(n.parse()?);
        }
        let model =
            ParakeetTDT::from_pretrained(dir, Some(cfg)).context("loading Parakeet TDT v3")?;
        Ok(Engine {
            model,
            hotwords: Vec::new(),
        })
    }

    /// Transcribe a slice and return word tokens relative to the slice start.
    pub fn transcribe(&mut self, audio: &[f32], hotwords: &[String]) -> Result<AsrResult> {
        if hotwords != self.hotwords.as_slice() {
            let hw: Vec<&str> = hotwords.iter().map(String::as_str).collect();
            self.model.set_hotwords(&hw, 1.5);
            self.hotwords = hotwords.to_vec();
        }
        let r = self
            .model
            .transcribe_samples(audio.to_vec(), 16_000, 1, Some(TimestampMode::Words))
            .context("transcribing")?;
        let tokens = r
            .tokens
            .iter()
            .map(|t| Token {
                text: t.text.clone(),
                start: t.start as f64,
                end: t.end as f64,
                confidence: 1.0,
            })
            .collect();
        Ok(AsrResult {
            kind: TokenKind::Word,
            tokens,
        })
    }

    pub fn job(&mut self, audio: &[f32], job: &AsrJob) -> Result<AsrResult> {
        let end = (job.end_sample as usize).min(audio.len());
        let start = (job.context_start_sample as usize).min(end);
        self.transcribe(&audio[start..end], &job.hotwords)
    }
}

fn config(args: &[String]) -> CoreConfig {
    let mut cfg = CoreConfig::default();
    if !flag(args, "--live") {
        cfg.live_interval_ms = 0;
    }
    if let Some(h) = opt(args, "--hotwords") {
        cfg.hotwords = h
            .split(',')
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect();
    }
    cfg
}

/// Each FLEURS utterance through the core (and optionally directly) → JSONL.
pub fn fleurs(args: &[String]) -> Result<()> {
    let tsv = opt(args, "--tsv").context("--tsv")?;
    let dir = Path::new(opt(args, "--audio-dir").context("--audio-dir")?);
    let out_path = opt(args, "--out").context("--out")?;
    let limit = opt(args, "--limit").map(str::parse).transpose()?;
    let direct = flag(args, "--direct");
    let rows = read_tsv(tsv, limit)?;
    let t_load = Instant::now();
    let mut engine = Engine::load(opt(args, "--model-dir").context("--model-dir")?)?;
    eprintln!("model loaded in {:.1}s", t_load.elapsed().as_secs_f64());

    let mut out = std::io::BufWriter::new(std::fs::File::create(out_path)?);
    let (mut audio_total, mut engine_total, mut direct_total) = (0.0, 0.0, 0.0);
    for (n, row) in rows.iter().enumerate() {
        let audio = read_wav(&dir.join(&row.file))?;
        let mut core = Core::new(config(args));
        let mut d = Driver::default();
        d.run(&mut core, &audio, &mut |job| engine.job(&audio, job))?;
        let secs = audio.len() as f64 / 16_000.0;
        audio_total += secs;
        engine_total += d.engine_time.as_secs_f64();
        let mut rec = serde_json::json!({
            "id": row.file, "ref": row.raw, "ref_norm": row.norm, "hyp": d.text(),
            "audio_s": secs, "engine_s": d.engine_time.as_secs_f64(), "core_s": d.core_time.as_secs_f64(),
            "segments": d.finals.len(), "jobs": d.jobs,
            "sentences": d.finals.iter().flat_map(|s| &s.sentences).map(|s| serde_json::json!({"start": s.start, "end": s.end, "text": s.text})).collect::<Vec<_>>(),
        });
        if direct {
            let t = Instant::now();
            let r = engine.transcribe(&audio, &[])?;
            direct_total += t.elapsed().as_secs_f64();
            let words = stt_core::text::words_from_word_tokens(&r.tokens);
            rec["hyp_direct"] = words
                .iter()
                .map(|w| w.text.as_str())
                .collect::<Vec<_>>()
                .join(" ")
                .into();
        }
        writeln!(out, "{rec}")?;
        if (n + 1) % 50 == 0 {
            eprintln!("{}/{} utterances", n + 1, rows.len());
        }
    }
    out.flush()?;
    eprintln!(
        "{}",
        serde_json::json!({"utterances": rows.len(), "audio_s": audio_total, "engine_s": engine_total,
            "rtfx_via_core": audio_total / engine_total, "direct_s": direct_total})
    );
    Ok(())
}

/// All FLEURS utterances concatenated into one long recording, pushed live through the core.
pub fn concat(args: &[String]) -> Result<()> {
    let tsv = opt(args, "--tsv").context("--tsv")?;
    let dir = Path::new(opt(args, "--audio-dir").context("--audio-dir")?);
    let out_path = opt(args, "--out").context("--out")?;
    let limit = opt(args, "--limit").map(str::parse).transpose()?;
    let gap: f64 = opt(args, "--gap").unwrap_or("1.0").parse()?;
    let rows = read_tsv(tsv, limit)?;
    let mut audio = Vec::new();
    let mut reference = Vec::new();
    for row in &rows {
        audio.extend(read_wav(&dir.join(&row.file))?);
        audio.extend(std::iter::repeat(0.0f32).take((gap * 16_000.0) as usize));
        reference.push(row.raw.clone());
    }
    let secs = audio.len() as f64 / 16_000.0;
    eprintln!(
        "concatenated {} utterances: {:.1} min",
        rows.len(),
        secs / 60.0
    );
    let mut engine = Engine::load(opt(args, "--model-dir").context("--model-dir")?)?;
    let mut core = Core::new(config(args));
    let mut d = Driver::default();
    let t = Instant::now();
    d.run(&mut core, &audio, &mut |job| engine.job(&audio, job))?;
    let wall = t.elapsed().as_secs_f64();
    let max_seg = d.finals.iter().map(|s| s.end - s.start).fold(0.0, f64::max);
    let summary = serde_json::json!({
        "audio_s": secs, "wall_s": wall, "engine_s": d.engine_time.as_secs_f64(), "core_s": d.core_time.as_secs_f64(),
        "rtfx": secs / wall, "jobs": d.jobs, "live_jobs": d.live_jobs, "final_segments": d.finals.len(),
        "max_segment_s": max_seg, "ref": reference.join(" "), "hyp": d.text(),
        "segments": d.finals.iter().map(|s| serde_json::json!({"id": s.id, "start": s.start, "end": s.end,
            "text": s.sentences.iter().map(|x| x.text.as_str()).collect::<Vec<_>>().join(" ")})).collect::<Vec<_>>(),
    });
    std::fs::write(out_path, serde_json::to_string_pretty(&summary)?)?;
    eprintln!(
        "audio {:.1} min, wall {:.1}s (rtfx {:.1}), engine {:.1}s, core {:.3}s, {} final segments, max {:.1}s",
        secs / 60.0, wall, secs / wall, d.engine_time.as_secs_f64(), d.core_time.as_secs_f64(), d.finals.len(), max_seg
    );
    Ok(())
}
