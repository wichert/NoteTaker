//! The transcript document: what the host stores (`transcript.json`), shows and exports.

use crate::{Segment, Sentence};
use serde::{Deserialize, Serialize};

/// Version of the stored JSON. Bump it, and keep reading older versions, when the shape changes.
pub const TRANSCRIPT_SCHEMA_VERSION: u32 = 1;

/// A new paragraph starts after a pause this long...
const PARAGRAPH_GAP_S: f64 = 2.0;
/// ...or once a paragraph is this long.
const PARAGRAPH_MAX_S: f64 = 45.0;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Transcript {
    pub schema_version: u32,
    /// Length of the recording in seconds.
    pub duration: f64,
    /// In time order.
    pub segments: Vec<Segment>,
}

/// A block of consecutive sentences, for reading and export. Speakers (M3) will start new ones.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Paragraph {
    pub start: f64,
    pub end: f64,
    pub sentences: Vec<Sentence>,
}

#[derive(Debug, Clone, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Error))]
pub enum CoreError {
    /// The JSON is not a transcript.
    InvalidTranscript { message: String },
    /// Written by a newer version of the app.
    UnsupportedVersion { version: u32 },
}

impl std::fmt::Display for CoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            CoreError::InvalidTranscript { message } => write!(f, "invalid transcript: {message}"),
            CoreError::UnsupportedVersion { version } => {
                write!(
                    f,
                    "transcript schema version {version} is newer than this app"
                )
            }
        }
    }
}

impl std::error::Error for CoreError {}

impl Transcript {
    pub fn empty(duration: f64) -> Self {
        Transcript {
            schema_version: TRANSCRIPT_SCHEMA_VERSION,
            duration,
            segments: Vec::new(),
        }
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).expect("transcripts always serialize")
    }

    pub fn from_json(json: &str) -> Result<Self, CoreError> {
        #[derive(Deserialize)]
        struct Version {
            schema_version: u32,
        }
        let v: Version = serde_json::from_str(json).map_err(|e| CoreError::InvalidTranscript {
            message: e.to_string(),
        })?;
        if v.schema_version > TRANSCRIPT_SCHEMA_VERSION {
            return Err(CoreError::UnsupportedVersion {
                version: v.schema_version,
            });
        }
        serde_json::from_str(json).map_err(|e| CoreError::InvalidTranscript {
            message: e.to_string(),
        })
    }

    pub fn word_count(&self) -> u64 {
        self.segments
            .iter()
            .flat_map(|s| &s.sentences)
            .map(|s| s.words.len() as u64)
            .sum()
    }

    /// Sentences grouped into paragraphs at long pauses, in time order.
    pub fn paragraphs(&self) -> Vec<Paragraph> {
        let mut out: Vec<Paragraph> = Vec::new();
        for seg in &self.segments {
            for sentence in &seg.sentences {
                match out.last_mut() {
                    Some(p)
                        if sentence.start - p.end < PARAGRAPH_GAP_S
                            && p.end - p.start < PARAGRAPH_MAX_S =>
                    {
                        p.end = p.end.max(sentence.end);
                        p.sentences.push(sentence.clone());
                    }
                    _ => out.push(Paragraph {
                        start: sentence.start,
                        end: sentence.end,
                        sentences: vec![sentence.clone()],
                    }),
                }
            }
        }
        out
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::{SegmentStatus, Word};

    pub(crate) fn sentence(text: &str, start: f64, end: f64) -> Sentence {
        let words: Vec<&str> = text.split(' ').collect();
        let step = (end - start) / words.len() as f64;
        Sentence {
            start,
            end,
            text: text.into(),
            words: words
                .iter()
                .enumerate()
                .map(|(i, w)| Word {
                    text: (*w).into(),
                    start: start + i as f64 * step,
                    end: start + (i + 1) as f64 * step,
                    confidence: 0.9,
                })
                .collect(),
        }
    }

    pub(crate) fn sample() -> Transcript {
        let seg = |id, sentences: Vec<Sentence>| Segment {
            id,
            start: sentences[0].start,
            end: sentences.last().unwrap().end,
            status: SegmentStatus::Final,
            sentences,
        };
        Transcript {
            schema_version: TRANSCRIPT_SCHEMA_VERSION,
            duration: 70.0,
            segments: vec![
                seg(
                    1,
                    vec![
                        sentence("Goedemorgen allemaal.", 1.0, 2.5),
                        sentence("We beginnen met de planning.", 2.7, 5.0),
                    ],
                ),
                seg(2, vec![sentence("Daarna het budget.", 5.5, 7.0)]),
                seg(3, vec![sentence("Na de pauze verder.", 12.0, 14.0)]),
            ],
        }
    }

    #[test]
    fn json_round_trip() {
        let t = sample();
        let json = t.to_json();
        assert!(json.contains("\"schema_version\": 1"));
        assert!(json.contains("\"status\": \"final\""));
        assert_eq!(Transcript::from_json(&json).unwrap(), t);
    }

    #[test]
    fn json_round_trip_is_exact_for_arbitrary_times() {
        let mut t = sample();
        for (i, seg) in t.segments.iter_mut().enumerate() {
            seg.start = 1.0 / 3.0 + i as f64 * 0.1;
            seg.sentences[0].words[0].start = 2.0_f64.sqrt() * (i + 1) as f64 + 1e-7;
            seg.sentences[0].words[0].confidence = 0.7329871;
        }
        assert_eq!(Transcript::from_json(&t.to_json()).unwrap(), t);
    }

    #[test]
    fn rejects_newer_and_invalid_json() {
        let newer = sample()
            .to_json()
            .replace("\"schema_version\": 1", "\"schema_version\": 9");
        assert_eq!(
            Transcript::from_json(&newer),
            Err(CoreError::UnsupportedVersion { version: 9 })
        );
        assert!(matches!(
            Transcript::from_json("{}"),
            Err(CoreError::InvalidTranscript { .. })
        ));
    }

    #[test]
    fn paragraphs_split_at_long_pauses() {
        let p = sample().paragraphs();
        assert_eq!(p.len(), 2);
        assert_eq!(p[0].sentences.len(), 3);
        assert_eq!((p[0].start, p[0].end), (1.0, 7.0));
        assert_eq!(p[1].sentences[0].text, "Na de pauze verder.");
        assert_eq!(sample().word_count(), 14);
    }
}
