//! The transcript document: what the host stores (`transcript.json`), shows and exports.

use crate::{Segment, Sentence, Speaker};
use serde::{Deserialize, Serialize};

/// The highest version of the stored JSON this app reads. Bump it, and keep reading older
/// versions, when the shape changes.
/// 2: speakers.
/// 3: word-list suggestions with a source (ADR 0010). Written only by a transcript that has one
/// (see [`Transcript::to_json`]), so every other transcript stays readable by an older app.
pub const TRANSCRIPT_SCHEMA_VERSION: u32 = 3;

/// The version a transcript without word-list suggestions is written with (and the one
/// [`Transcript::empty`] and [`crate::Core::transcript`] start with).
pub const TRANSCRIPT_SCHEMA_WRITTEN: u32 = 2;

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
    /// Everyone who speaks, by number. Names are the user's.
    #[serde(default)]
    pub speakers: Vec<Speaker>,
    /// Words that are probably wrong, to take over or ignore (ADR 0007). Not stored when empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[cfg_attr(feature = "uniffi", uniffi(default = []))]
    pub suggestions: Vec<crate::suggestions::StoredSuggestion>,
    /// Suggestions a person ignored: not made again.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[cfg_attr(feature = "uniffi", uniffi(default = []))]
    pub dismissed: Vec<crate::suggestions::DismissedSuggestion>,
}

/// A block of consecutive sentences by one speaker, for reading and export.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Paragraph {
    pub start: f64,
    pub end: f64,
    pub speaker: Option<u32>,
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
            schema_version: TRANSCRIPT_SCHEMA_WRITTEN,
            duration,
            segments: Vec::new(),
            speakers: Vec::new(),
            suggestions: Vec::new(),
            dismissed: Vec::new(),
        }
    }

    /// The stored JSON. Its version is 3 when a suggestion has kind
    /// [`SuggestionKind::WordList`](crate::suggestions::SuggestionKind::WordList) or a source
    /// (an older app then says "newer version" instead of failing on them), and otherwise the
    /// transcript's own, at most [`TRANSCRIPT_SCHEMA_WRITTEN`].
    pub fn to_json(&self) -> String {
        let version = self.written_version();
        let json = if version == self.schema_version {
            serde_json::to_string_pretty(self)
        } else {
            serde_json::to_string_pretty(&Transcript {
                schema_version: version,
                ..self.clone()
            })
        };
        json.expect("transcripts always serialize")
    }

    fn written_version(&self) -> u32 {
        let word_list = self
            .suggestions
            .iter()
            .any(|s| s.kind == crate::suggestions::SuggestionKind::WordList || s.source.is_some());
        if word_list {
            3
        } else {
            self.schema_version.min(TRANSCRIPT_SCHEMA_WRITTEN)
        }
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

    /// Sentences grouped into paragraphs at a change of speaker or a long pause, in time order.
    pub fn paragraphs(&self) -> Vec<Paragraph> {
        let mut out: Vec<Paragraph> = Vec::new();
        for seg in &self.segments {
            for sentence in &seg.sentences {
                match out.last_mut() {
                    Some(p)
                        if sentence.speaker == p.speaker
                            && sentence.start - p.end < PARAGRAPH_GAP_S
                            && p.end - p.start < PARAGRAPH_MAX_S =>
                    {
                        p.end = p.end.max(sentence.end);
                        p.sentences.push(sentence.clone());
                    }
                    _ => out.push(Paragraph {
                        start: sentence.start,
                        end: sentence.end,
                        speaker: sentence.speaker,
                        sentences: vec![sentence.clone()],
                    }),
                }
            }
        }
        out
    }

    /// The name shown for a speaker: the user's, or "Spreker {id}" in `fallback` form (the host
    /// passes its localized "Spreker %d"; `{}` is replaced by the number).
    pub fn speaker_label(&self, id: u32, fallback: &str) -> String {
        self.speakers
            .iter()
            .find(|s| s.id == id)
            .and_then(|s| s.name.clone())
            .unwrap_or_else(|| fallback.replace("{}", &id.to_string()))
    }

    /// Makes `speakers` list exactly the speakers of the sentences, in number order, keeping
    /// names.
    pub fn refresh_speakers(&mut self) {
        let mut ids: Vec<u32> = self
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .filter_map(|s| s.speaker)
            .collect();
        ids.sort_unstable();
        ids.dedup();
        let old = std::mem::take(&mut self.speakers);
        self.speakers = ids
            .into_iter()
            .map(|id| Speaker {
                id,
                name: old.iter().find(|s| s.id == id).and_then(|s| s.name.clone()),
            })
            .collect();
    }

    /// Names a speaker everywhere. An empty name goes back to "Spreker {id}".
    pub fn rename_speaker(&mut self, id: u32, name: &str) {
        let name = name.trim();
        if let Some(s) = self.speakers.iter_mut().find(|s| s.id == id) {
            s.name = (!name.is_empty()).then(|| name.to_string());
        }
    }

    /// The speaker with this exact name (ignoring case and spaces around it), other than `except`.
    pub fn speaker_named(&self, name: &str, except: u32) -> Option<u32> {
        let name = name.trim().to_lowercase();
        self.speakers
            .iter()
            .find(|s| {
                s.id != except
                    && s.name.as_deref().map(|n| n.trim().to_lowercase()) == Some(name.clone())
            })
            .map(|s| s.id)
    }

    /// Everything `from` says becomes `into`'s; `from` disappears.
    pub fn merge_speakers(&mut self, from: u32, into: u32) {
        for sentence in self.segments.iter_mut().flat_map(|s| &mut s.sentences) {
            if sentence.speaker == Some(from) {
                sentence.speaker = Some(into);
            }
        }
        self.refresh_speakers();
    }

    /// A number no speaker has yet.
    pub fn new_speaker_id(&self) -> u32 {
        self.speakers.iter().map(|s| s.id).max().unwrap_or(0) + 1
    }

    /// Gives the sentences that start in `[start, end]` (a paragraph) to `speaker`, which may be
    /// a new number from [`Transcript::new_speaker_id`].
    pub fn set_speaker(&mut self, start: f64, end: f64, speaker: u32) {
        for sentence in self.segments.iter_mut().flat_map(|s| &mut s.sentences) {
            if sentence.start >= start && sentence.start <= end {
                sentence.speaker = Some(speaker);
            }
        }
        self.refresh_speakers();
    }

    /// Gives words `first..first + count` (by place among all words, as in
    /// [`Transcript::edit_words`]) to `speaker`, or to a new speaker (`None`). A sentence the
    /// words cover only partly is split where they start and end, so they can be a paragraph of
    /// their own. If nobody has a speaker yet, the other words first become one speaker's, so the
    /// recording then has two. Returns false (and changes nothing) for a range outside the
    /// transcript.
    pub fn give_words(&mut self, first: usize, count: usize, speaker: Option<u32>) -> bool {
        let at = crate::corrections::positions(self);
        if count == 0 || first + count > at.len() {
            return false;
        }
        let nobody = self
            .segments
            .iter()
            .flat_map(|s| &s.sentences)
            .all(|s| s.speaker.is_none());
        if nobody && speaker.is_none() {
            let everyone = self.new_speaker_id();
            for sentence in self.segments.iter_mut().flat_map(|s| &mut s.sentences) {
                sentence.speaker = Some(everyone);
            }
            self.refresh_speakers();
        }
        let speaker = speaker.unwrap_or_else(|| self.new_speaker_id());
        let (from, to) = (at[first], at[first + count - 1]);
        // Back to front, so the places of the sentences still to do stay the same.
        for g in (from.0..=to.0).rev() {
            let sentences = &mut self.segments[g].sentences;
            // All its words were removed. (The first and last segment have a selected word.)
            if sentences.is_empty() {
                continue;
            }
            let lo = if g == from.0 { from.1 } else { 0 };
            let hi = if g == to.0 { to.1 } else { sentences.len() - 1 };
            for s in (lo..=hi).rev() {
                let sentence = &sentences[s];
                if sentence.speaker == Some(speaker) {
                    continue;
                }
                let start = if (g, s) == (from.0, from.1) {
                    from.2
                } else {
                    0
                };
                let end = if (g, s) == (to.0, to.1) {
                    to.2 + 1
                } else {
                    sentence.words.len()
                };
                let mut parts = Vec::new();
                for (range, who) in [
                    (0..start, sentence.speaker),
                    (start..end, Some(speaker)),
                    (end..sentence.words.len(), sentence.speaker),
                ] {
                    if !range.is_empty() {
                        let mut part = crate::text::make_sentence(sentence.words[range].to_vec());
                        part.speaker = who;
                        parts.push(part);
                    }
                }
                if let [only] = parts.as_slice() {
                    // Not split: keep the sentence as it was (its text and times).
                    sentences[s].speaker = only.speaker;
                } else {
                    sentences.splice(s..=s, parts);
                }
            }
        }
        self.refresh_speakers();
        true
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
            speaker: None,
            words: words
                .iter()
                .enumerate()
                .map(|(i, w)| Word {
                    text: (*w).into(),
                    start: start + i as f64 * step,
                    end: start + (i + 1) as f64 * step,
                    confidence: 0.9,
                    edited: false,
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
            schema_version: TRANSCRIPT_SCHEMA_WRITTEN,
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
            speakers: Vec::new(),
            suggestions: Vec::new(),
            dismissed: Vec::new(),
        }
    }

    #[test]
    fn json_round_trip() {
        let t = sample();
        let json = t.to_json();
        assert!(json.contains("\"schema_version\": 2"));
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
            .replace("\"schema_version\": 2", "\"schema_version\": 9");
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
    fn rejects_newer_and_reads_version_3() {
        let v3 = sample()
            .to_json()
            .replace("\"schema_version\": 2", "\"schema_version\": 3");
        assert_eq!(Transcript::from_json(&v3).unwrap().schema_version, 3);
        let newer = sample()
            .to_json()
            .replace("\"schema_version\": 2", "\"schema_version\": 4");
        assert_eq!(
            Transcript::from_json(&newer),
            Err(CoreError::UnsupportedVersion { version: 4 })
        );
    }

    #[test]
    fn reads_version_2_transcripts() {
        let v2 = r#"{"schema_version": 2, "duration": 3.0, "segments": [{"id": 1, "start": 0.0,
            "end": 2.0, "status": "final", "sentences": [{"start": 0.0, "end": 2.0, "text": "Hallo daar.",
            "speaker": 1, "words": [{"text": "Hallo", "start": 0.0, "end": 1.0, "confidence": 0.9},
            {"text": "daar.", "start": 1.0, "end": 2.0, "confidence": 0.9}]}]}],
            "speakers": [{"id": 1, "name": "Anna"}],
            "suggestions": [{"id": 1, "start": 1.0, "old_text": "daar.", "new_text": "maar.",
            "kind": "model"}]}"#;
        let t = Transcript::from_json(v2).unwrap();
        assert_eq!(t.schema_version, 2);
        assert_eq!(t.speaker_label(1, "Spreker {}"), "Anna");
        assert_eq!(t.suggestions[0].source, None);
        assert_eq!(t.suggestions()[0].new_text, "maar.");
        // Written back as version 2, with nothing new.
        let json = t.to_json();
        assert!(json.contains("\"schema_version\": 2") && !json.contains("source"));
        assert_eq!(Transcript::from_json(&json).unwrap(), t);
    }

    #[test]
    fn a_transcript_with_a_word_list_suggestion_is_written_as_version_3() {
        use crate::suggestions::{StoredSuggestion, SuggestionKind};
        let mut t = sample();
        // "planning." (word 6).
        let w = t.words()[6].clone();
        t.suggestions.push(StoredSuggestion {
            id: 1,
            start: w.start,
            old_text: w.text,
            new_text: "Planning.".into(),
            kind: SuggestionKind::WordList,
            source: Some("recording".into()),
        });
        let json = t.to_json();
        assert!(json.contains("\"schema_version\": 3"), "{json}");
        // The value itself is left as it is.
        assert_eq!(t.schema_version, TRANSCRIPT_SCHEMA_WRITTEN);
        let back = Transcript::from_json(&json).unwrap();
        assert_eq!(back.schema_version, 3);
        assert_eq!(back.suggestions, t.suggestions);
        // Taken over, nothing needs version 3 any more.
        let mut back = back;
        assert_eq!(back.accept_suggestions(SuggestionKind::WordList), 1);
        assert!(back.to_json().contains("\"schema_version\": 2"));
        // Version 1 stays version 1.
        let mut v1 = sample();
        v1.schema_version = 1;
        assert!(v1.to_json().contains("\"schema_version\": 1"));
    }

    #[test]
    fn terms_found_in_a_transcript() {
        let mut t = sample();
        t.segments[2].sentences.push(sentence(
            "Bruidsschat bij de mensen die leiden.",
            14.5,
            16.0,
        ));
        let cases = [
            ("Leiden", false), // only the verb, mid-sentence
            ("leiden", true),
            ("bruidsschat", true), // at a sentence start
            ("Bruidsschat", true),
            ("planning", true),
            ("met de planning", true),
            ("Met de planning", false), // a capital mid-sentence
            ("goedemorgen allemaal", true),
            ("pauze verder", true),
            ("budget Na", true), // across a sentence end, punctuation left out
            ("budget na", false),
            ("Daarna het budget. Na", true),
            ("", false),
        ];
        let texts: Vec<String> = cases.iter().map(|c| c.0.to_string()).collect();
        let want: Vec<bool> = cases.iter().map(|c| c.1).collect();
        assert_eq!(t.contains_terms(&texts), want);
        // Words given to another speaker are a sentence of their own, but start none: "met"
        // has no capital there.
        assert!(t.give_words(4, 2, Some(2)));
        assert_eq!(t.segments[0].sentences[2].words[0].text, "met");
        let texts = ["Met de planning".to_string(), "met de planning".to_string()];
        assert_eq!(t.contains_terms(&texts), [false, true]);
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

    #[test]
    fn reads_version_1_without_speakers() {
        let v1 = r#"{"schema_version": 1, "duration": 3.0, "segments": [{"id": 1, "start": 0.0,
            "end": 2.0, "status": "final", "sentences": [{"start": 0.0, "end": 2.0, "text": "Hallo.",
            "words": [{"text": "Hallo.", "start": 0.0, "end": 2.0, "confidence": 0.9}]}]}]}"#;
        let t = Transcript::from_json(v1).unwrap();
        assert_eq!(t.segments[0].sentences[0].speaker, None);
        assert!(t.speakers.is_empty());
    }

    fn with_speakers() -> Transcript {
        let mut t = sample();
        for (seg, id) in t.segments.iter_mut().zip([1, 2, 1]) {
            for s in &mut seg.sentences {
                s.speaker = Some(id);
            }
        }
        t.refresh_speakers();
        t
    }

    #[test]
    fn paragraphs_split_at_a_change_of_speaker() {
        let p = with_speakers().paragraphs();
        let got: Vec<(Option<u32>, usize)> =
            p.iter().map(|p| (p.speaker, p.sentences.len())).collect();
        assert_eq!(got, vec![(Some(1), 2), (Some(2), 1), (Some(1), 1)]);
    }

    #[test]
    fn naming_merging_and_moving_speakers() {
        let mut t = with_speakers();
        assert_eq!(t.speakers.len(), 2);
        assert_eq!(t.speaker_label(2, "Spreker {}"), "Spreker 2");
        t.rename_speaker(1, "  Anna ");
        assert_eq!(t.speaker_label(1, "Spreker {}"), "Anna");
        assert_eq!(t.speaker_named("anna", 2), Some(1));
        assert_eq!(t.speaker_named("anna", 1), None);
        // Moving the second paragraph to a new speaker, then merging it back into Anna.
        let new = t.new_speaker_id();
        t.set_speaker(5.5, 7.0, new);
        assert_eq!(
            t.speakers.iter().map(|s| s.id).collect::<Vec<_>>(),
            vec![1, 3]
        );
        t.merge_speakers(3, 1);
        assert_eq!(t.speakers.len(), 1);
        assert_eq!(t.paragraphs().len(), 2); // only the long pause splits now
        t.rename_speaker(1, "");
        assert_eq!(t.speaker_label(1, "Spreker {}"), "Spreker 1");
        assert_eq!(Transcript::from_json(&t.to_json()).unwrap(), t);
    }

    /// (speaker, text) of every paragraph.
    fn said(t: &Transcript) -> Vec<(Option<u32>, String)> {
        t.paragraphs()
            .iter()
            .map(|p| {
                let words: Vec<&str> = p
                    .sentences
                    .iter()
                    .flat_map(|s| &s.words)
                    .map(|w| w.text.as_str())
                    .collect();
                (p.speaker, words.join(" "))
            })
            .collect()
    }

    #[test]
    fn giving_words_in_a_sentence_to_another_speaker_splits_it() {
        let mut t = with_speakers();
        let words = t.words();
        // "met de" in "We beginnen met de planning." (words 4 and 5).
        assert!(t.give_words(4, 2, Some(2)));
        assert_eq!(
            said(&t),
            vec![
                (Some(1), "Goedemorgen allemaal. We beginnen".into()),
                (Some(2), "met de".into()),
                (Some(1), "planning.".into()),
                (Some(2), "Daarna het budget.".into()),
                (Some(1), "Na de pauze verder.".into()),
            ]
        );
        // The words themselves, their places and times stay the same.
        assert_eq!(t.words(), words);
        let split = &t.segments[0].sentences;
        assert_eq!(split.len(), 4);
        assert_eq!(
            (split[2].text.as_str(), split[2].start),
            ("met de", words[4].start)
        );
        assert_eq!(split[2].end, words[5].end);
        // The sentence before is untouched.
        assert_eq!(split[0], with_speakers().segments[0].sentences[0]);
        assert_eq!(Transcript::from_json(&t.to_json()).unwrap(), t);
    }

    #[test]
    fn giving_words_across_sentences_and_segments() {
        let mut t = with_speakers();
        // "planning." to "Daarna": the end of segment 1 and the start of segment 2, to someone new.
        assert!(t.give_words(6, 2, None));
        assert_eq!(
            said(&t),
            vec![
                (Some(1), "Goedemorgen allemaal. We beginnen met de".into()),
                (Some(3), "planning. Daarna".into()),
                (Some(2), "het budget.".into()),
                (Some(1), "Na de pauze verder.".into()),
            ]
        );
        assert_eq!(
            t.speakers.iter().map(|s| s.id).collect::<Vec<_>>(),
            vec![1, 2, 3]
        );
        // Whole sentences keep their text and are not split.
        let mut t = with_speakers();
        assert!(t.give_words(2, 6, Some(2)));
        assert_eq!(t.segments[0].sentences.len(), 2);
        assert_eq!(t.segments[1].sentences.len(), 1);
        assert_eq!(
            said(&t)[..2],
            [
                (Some(1), "Goedemorgen allemaal.".into()),
                (
                    Some(2),
                    "We beginnen met de planning. Daarna het budget.".into()
                ),
            ]
        );
    }

    #[test]
    fn giving_words_when_nobody_has_a_speaker_makes_two() {
        let mut t = sample();
        assert!(t.give_words(7, 3, None));
        assert_eq!(
            said(&t),
            vec![
                (
                    Some(1),
                    "Goedemorgen allemaal. We beginnen met de planning.".into()
                ),
                (Some(2), "Daarna het budget.".into()),
                (Some(1), "Na de pauze verder.".into()),
            ]
        );
        assert_eq!(t.speakers.len(), 2);
    }

    #[test]
    fn giving_words_across_a_segment_without_words() {
        let mut t = sample();
        for (seg, (text, who)) in
            t.segments
                .iter_mut()
                .zip([("Dat is goed.", 1), ("Ja.", 1), ("Dat doe ik.", 2)])
        {
            seg.sentences = vec![sentence(text, seg.start, seg.end)];
            seg.sentences[0].speaker = Some(who);
        }
        t.refresh_speakers();
        // "Ja." is removed, which leaves its segment empty.
        assert!(t.edit_words(3, 1, ""));
        assert!(t.segments[1].sentences.is_empty());
        // "goed." and "Dat", on either side of it.
        assert!(t.give_words(2, 2, Some(2)));
        let got: Vec<Vec<(Option<u32>, &str)>> = t
            .segments
            .iter()
            .map(|g| {
                let sentences = g.sentences.iter();
                sentences.map(|s| (s.speaker, s.text.as_str())).collect()
            })
            .collect();
        assert_eq!(
            got,
            [
                vec![(Some(1), "Dat is"), (Some(2), "goed.")],
                vec![],
                vec![(Some(2), "Dat doe ik.")],
            ]
        );
    }

    #[test]
    fn giving_words_outside_the_transcript_changes_nothing() {
        let mut t = with_speakers();
        let n = t.words().len();
        assert!(!t.give_words(n - 1, 2, Some(2)));
        assert!(!t.give_words(0, 0, None));
        assert_eq!(t, with_speakers());
    }
}
