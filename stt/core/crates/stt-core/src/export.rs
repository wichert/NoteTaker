//! Export formats. Every host offers the same files, so they are built here.

use crate::{Sentence, Transcript, Word};
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum ExportFormat {
    /// Plain text, one paragraph per block.
    Text,
    /// Title, then one paragraph per block, led by the speaker's name in bold.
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

/// `speaker_label` names unnamed speakers: the host's localized "Spreker {}", where `{}` becomes
/// the number.
pub fn export(t: &Transcript, format: ExportFormat, title: &str, speaker_label: &str) -> String {
    let name = |id: Option<u32>| id.map(|id| t.speaker_label(id, speaker_label));
    match format {
        ExportFormat::Text => text(t, title, name),
        ExportFormat::Markdown => markdown(t, title, name),
        ExportFormat::Srt => subtitles(t, false, name),
        ExportFormat::WebVtt => subtitles(t, true, name),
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

fn text(t: &Transcript, title: &str, name: impl Fn(Option<u32>) -> Option<String>) -> String {
    let mut out = String::new();
    if !title.is_empty() {
        out.push_str(title);
        out.push_str("\n\n");
    }
    let paras: Vec<String> = t
        .paragraphs()
        .iter()
        .map(|p| match name(p.speaker) {
            Some(n) => format!("{n}: {}", paragraph_text(&p.sentences)),
            None => paragraph_text(&p.sentences),
        })
        .collect();
    out.push_str(&paras.join("\n\n"));
    out.push('\n');
    out
}

fn markdown(t: &Transcript, title: &str, name: impl Fn(Option<u32>) -> Option<String>) -> String {
    let mut out = String::new();
    if !title.is_empty() {
        out.push_str(&format!("# {}\n\n", title.replace('\n', " ")));
    }
    let paras: Vec<String> = t
        .paragraphs()
        .iter()
        .map(|p| match name(p.speaker) {
            Some(n) => format!(
                "**{}** {}",
                n.replace('\n', " ").replace('*', "\\*"),
                paragraph_text(&p.sentences)
            ),
            None => paragraph_text(&p.sentences),
        })
        .collect();
    out.push_str(&paras.join("\n\n"));
    out.push('\n');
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

fn subtitles(t: &Transcript, vtt: bool, name: impl Fn(Option<u32>) -> Option<String>) -> String {
    // The speaker's name starts the first cue after a change of speaker.
    let mut all: Vec<Cue> = Vec::new();
    let mut last = None;
    for sentence in t.segments.iter().flat_map(|s| &s.sentences) {
        let mut cs = cues(sentence);
        if sentence.speaker.is_some() && sentence.speaker != last {
            if let (Some(c), Some(n)) = (cs.first_mut(), name(sentence.speaker)) {
                c.text = format!("{n}: {}", c.text);
            }
        }
        last = sentence.speaker;
        all.append(&mut cs);
    }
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
            export(&t, ExportFormat::Text, "Overleg", "Spreker {}"),
            "Overleg\n\nGoedemorgen allemaal. We beginnen met de planning. Daarna het budget.\n\nNa de pauze verder.\n"
        );
        assert_eq!(
            export(&t, ExportFormat::Markdown, "Overleg", "Spreker {}"),
            "# Overleg\n\nGoedemorgen allemaal. We beginnen met de planning. Daarna het budget.\n\nNa de pauze verder.\n"
        );
    }

    #[test]
    fn srt_and_vtt() {
        let t = sample();
        let srt = export(&t, ExportFormat::Srt, "", "Spreker {}");
        assert!(srt.starts_with("1\n00:00:01,000 --> 00:00:02,500\nGoedemorgen allemaal.\n\n2\n"));
        let vtt = export(&t, ExportFormat::WebVtt, "", "Spreker {}");
        assert!(
            vtt.starts_with("WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nGoedemorgen allemaal.\n\n")
        );
        assert_eq!(srt.matches(" --> ").count(), 4);
    }

    #[test]
    fn speakers_are_named_in_every_format() {
        let mut t = sample();
        for (seg, id) in t.segments.iter_mut().zip([1, 2, 1]) {
            for s in &mut seg.sentences {
                s.speaker = Some(id);
            }
        }
        t.refresh_speakers();
        t.rename_speaker(1, "Anna");
        assert_eq!(
            export(&t, ExportFormat::Text, "", "Spreker {}"),
            "Anna: Goedemorgen allemaal. We beginnen met de planning.\n\nSpreker 2: Daarna het budget.\n\nAnna: Na de pauze verder.\n"
        );
        assert_eq!(
            export(&t, ExportFormat::Markdown, "", "Speaker {}"),
            "**Anna** Goedemorgen allemaal. We beginnen met de planning.\n\n**Speaker 2** Daarna het budget.\n\n**Anna** Na de pauze verder.\n"
        );
        let srt = export(&t, ExportFormat::Srt, "", "Spreker {}");
        assert!(srt.contains("\nAnna: Goedemorgen allemaal.\n"));
        assert!(srt.contains("\nWe beginnen met de planning.\n")); // same speaker: no name
        assert!(srt.contains("\nSpreker 2: Daarna het budget.\n"));
        t.rename_speaker(2, "*Bea*");
        assert!(export(&t, ExportFormat::Markdown, "", "Speaker {}")
            .contains("\n\n**\\*Bea\\*** Daarna het budget.\n"));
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
