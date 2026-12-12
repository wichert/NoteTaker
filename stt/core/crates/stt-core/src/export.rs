//! Export formats. Every host offers the same files, so they are built here.

use crate::{Sentence, Transcript, Word};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum ExportFormat {
    /// Plain text, one paragraph per block.
    Text,
    /// Title, then paragraphs with a time stamp.
    Markdown,
    /// SubRip subtitles.
    Srt,
    /// WebVTT subtitles.
    WebVtt,
    /// The transcript document itself.
    Json,
}

impl ExportFormat {
    pub fn file_extension(self) -> &'static str {
        match self {
            ExportFormat::Text => "txt",
            ExportFormat::Markdown => "md",
            ExportFormat::Srt => "srt",
            ExportFormat::WebVtt => "vtt",
            ExportFormat::Json => "json",
        }
    }
}

/// Subtitle lines are wrapped at this many characters, two lines per cue at most.
const LINE_CHARS: usize = 42;
const CUE_MAX_S: f64 = 7.0;
const CUE_MIN_S: f64 = 0.8;

pub fn export(t: &Transcript, format: ExportFormat, title: &str) -> String {
    match format {
        ExportFormat::Text => text(t, title),
        ExportFormat::Markdown => markdown(t, title),
        ExportFormat::Srt => subtitles(t, false),
        ExportFormat::WebVtt => subtitles(t, true),
        ExportFormat::Json => t.to_json(),
    }
}

fn paragraph_text(sentences: &[Sentence]) -> String {
    sentences
        .iter()
        .map(|s| s.text.as_str())
        .collect::<Vec<_>>()
        .join(" ")
}

fn text(t: &Transcript, title: &str) -> String {
    let mut out = String::new();
    if !title.is_empty() {
        out.push_str(title);
        out.push_str("\n\n");
    }
    let paras: Vec<String> = t
        .paragraphs()
        .iter()
        .map(|p| paragraph_text(&p.sentences))
        .collect();
    out.push_str(&paras.join("\n\n"));
    out.push('\n');
    out
}

fn markdown(t: &Transcript, title: &str) -> String {
    let mut out = String::new();
    if !title.is_empty() {
        out.push_str(&format!("# {}\n\n", title.replace('\n', " ")));
    }
    for p in t.paragraphs() {
        out.push_str(&format!(
            "**{}** {}\n\n",
            clock(p.start),
            paragraph_text(&p.sentences)
        ));
    }
    out
}

/// `4:05`, `1:04:05`.
pub fn clock(secs: f64) -> String {
    let s = secs.max(0.0).floor() as u64;
    let (h, m, s) = (s / 3600, s / 60 % 60, s % 60);
    if h > 0 {
        format!("{h}:{m:02}:{s:02}")
    } else {
        format!("{m}:{s:02}")
    }
}

fn subtitle_time(secs: f64, vtt: bool) -> String {
    let ms = (secs.max(0.0) * 1000.0).round() as u64;
    let (h, m, s, ms) = (ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000);
    let sep = if vtt { '.' } else { ',' };
    format!("{h:02}:{m:02}:{s:02}{sep}{ms:03}")
}

struct Cue {
    start: f64,
    end: f64,
    text: String,
}

/// Split a sentence into cues of at most two lines and `CUE_MAX_S`, at word boundaries.
fn cues(sentence: &Sentence) -> Vec<Cue> {
    let mut out = Vec::new();
    let mut cur: Vec<&Word> = Vec::new();
    let flush = |cur: &mut Vec<&Word>, out: &mut Vec<Cue>| {
        if let (Some(first), Some(last)) = (cur.first(), cur.last()) {
            out.push(Cue {
                start: first.start,
                end: last.end,
                text: wrap(&cur.iter().map(|w| w.text.as_str()).collect::<Vec<_>>()),
            });
        }
        cur.clear();
    };
    for w in &sentence.words {
        let chars: usize = cur
            .iter()
            .map(|w| w.text.chars().count() + 1)
            .sum::<usize>()
            + w.text.chars().count();
        let too_long = chars > 2 * LINE_CHARS;
        let too_slow = cur.first().is_some_and(|f| w.end - f.start > CUE_MAX_S);
        if !cur.is_empty() && (too_long || too_slow) {
            flush(&mut cur, &mut out);
        }
        cur.push(w);
    }
    flush(&mut cur, &mut out);
    out
}

/// Two balanced lines when the text does not fit on one.
fn wrap(words: &[&str]) -> String {
    let one = words.join(" ");
    if one.chars().count() <= LINE_CHARS || words.len() < 2 {
        return one;
    }
    let total = one.chars().count();
    let mut best = (usize::MAX, 1);
    let mut left = 0;
    for i in 1..words.len() {
        left += words[i - 1].chars().count() + usize::from(i > 1);
        let right = total - left - 1;
        let diff = left.abs_diff(right);
        if diff < best.0 {
            best = (diff, i);
        }
    }
    format!(
        "{}\n{}",
        words[..best.1].join(" "),
        words[best.1..].join(" ")
    )
}

fn subtitles(t: &Transcript, vtt: bool) -> String {
    let mut all: Vec<Cue> = t
        .segments
        .iter()
        .flat_map(|s| &s.sentences)
        .flat_map(cues)
        .collect();
    // Give short cues time to read, without running into the next one.
    for i in 0..all.len() {
        let next = all.get(i + 1).map(|c| c.start).unwrap_or(f64::INFINITY);
        let c = &mut all[i];
        c.end = c.end.max(c.start + CUE_MIN_S).min(next).max(c.start);
    }
    let mut out = String::new();
    if vtt {
        out.push_str("WEBVTT\n\n");
    }
    for (i, c) in all.iter().enumerate() {
        if !vtt {
            out.push_str(&format!("{}\n", i + 1));
        }
        out.push_str(&format!(
            "{} --> {}\n{}\n\n",
            subtitle_time(c.start, vtt),
            subtitle_time(c.end, vtt),
            c.text
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transcript::tests::{sample, sentence};

    #[test]
    fn plain_text_and_markdown() {
        let t = sample();
        assert_eq!(
            export(&t, ExportFormat::Text, "Overleg"),
            "Overleg\n\nGoedemorgen allemaal. We beginnen met de planning. Daarna het budget.\n\nNa de pauze verder.\n"
        );
        let md = export(&t, ExportFormat::Markdown, "Overleg");
        assert!(md.starts_with("# Overleg\n\n**0:01** Goedemorgen allemaal."));
        assert!(md.contains("\n\n**0:12** Na de pauze verder.\n"));
    }

    #[test]
    fn srt_and_vtt() {
        let t = sample();
        let srt = export(&t, ExportFormat::Srt, "");
        assert!(srt.starts_with("1\n00:00:01,000 --> 00:00:02,500\nGoedemorgen allemaal.\n\n2\n"));
        let vtt = export(&t, ExportFormat::WebVtt, "");
        assert!(
            vtt.starts_with("WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nGoedemorgen allemaal.\n\n")
        );
        assert_eq!(srt.matches(" --> ").count(), 4);
    }

    #[test]
    fn long_sentences_become_several_wrapped_cues() {
        let long = sentence(
            "Dit is een heel lange zin die echt niet op een enkele regel past en daarom over meerdere ondertitels verdeeld moet worden.",
            0.0,
            12.0,
        );
        let c = cues(&long);
        assert!(c.len() >= 2);
        for cue in &c {
            assert!(cue.end - cue.start <= CUE_MAX_S + 1e-9);
            for line in cue.text.lines() {
                assert!(line.chars().count() <= LINE_CHARS + 10, "{line}");
            }
            assert!(cue.text.lines().count() <= 2);
        }
    }

    #[test]
    fn clock_format() {
        assert_eq!(clock(5.9), "0:05");
        assert_eq!(clock(245.0), "4:05");
        assert_eq!(clock(3845.0), "1:04:05");
        assert_eq!(subtitle_time(3845.25, false), "01:04:05,250");
    }
}
