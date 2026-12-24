//! The journal of a recording in progress: an append-only file of JSON lines that the host writes
//! as segments become final, so a crash loses at most the utterance being spoken.
//!
//! Each final segment is written as a `segment` line, then a `checkpoint` line from
//! [`Core::checkpoint`](crate::Core::checkpoint). After a crash, [`read_journal`] gives back what a
//! resumed core needs.

use crate::{Checkpoint, Segment, SegmentStatus};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Entry {
    Segment { segment: Segment },
    Checkpoint { checkpoint: Checkpoint },
}

/// What a journal holds: the last checkpoint, and the final segments it covers.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct JournalState {
    pub checkpoint: Option<Checkpoint>,
    /// Final segments before the checkpoint, in time order.
    pub segments: Vec<Segment>,
}

fn line(entry: &Entry) -> String {
    let mut s = serde_json::to_string(entry).expect("journal entries serialize");
    s.push('\n');
    s
}

/// A journal line (with its newline) for a segment that just became final.
pub fn journal_segment_line(segment: &Segment) -> String {
    line(&Entry::Segment {
        segment: segment.clone(),
    })
}

/// A journal line (with its newline) for the core's latest checkpoint.
pub fn journal_checkpoint_line(checkpoint: &Checkpoint) -> String {
    line(&Entry::Checkpoint {
        checkpoint: checkpoint.clone(),
    })
}

/// Reads a journal back. Lines that do not parse (the last one, cut off by a crash) are skipped;
/// a segment written twice keeps its latest version. Without a checkpoint nothing is kept.
///
/// The host writes a changed word list on the first checkpoint line after the change only (ADR
/// 0010), so the last list seen is carried forward to the last checkpoint.
pub fn read_journal(text: &str) -> JournalState {
    let mut checkpoint: Option<Checkpoint> = None;
    let mut last_vocabulary = None;
    let mut segments = BTreeMap::new();
    for entry in text
        .lines()
        .filter_map(|l| serde_json::from_str::<Entry>(l).ok())
    {
        match entry {
            Entry::Segment { segment } => {
                segments.insert(segment.id, segment);
            }
            Entry::Checkpoint { checkpoint: c } => {
                if c.vocabulary.is_some() {
                    last_vocabulary = c.vocabulary.clone();
                }
                checkpoint = Some(c);
            }
        }
    }
    let Some(mut checkpoint) = checkpoint else {
        return JournalState {
            checkpoint: None,
            segments: Vec::new(),
        };
    };
    if checkpoint.vocabulary.is_none() {
        checkpoint.vocabulary = last_vocabulary;
    }
    let mut segments: Vec<Segment> = segments
        .into_values()
        .filter(|s| s.id < checkpoint.next_segment_id && s.status == SegmentStatus::Final)
        .collect();
    segments.sort_by(|a, b| a.start.total_cmp(&b.start));
    JournalState {
        checkpoint: Some(checkpoint),
        segments,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn segment(id: u64, text: &str) -> Segment {
        Segment {
            id,
            start: id as f64,
            end: id as f64 + 0.5,
            status: SegmentStatus::Final,
            sentences: vec![crate::Sentence {
                speaker: None,
                start: id as f64,
                end: id as f64 + 0.5,
                text: text.into(),
                words: Vec::new(),
            }],
        }
    }

    fn checkpoint(next: u64) -> Checkpoint {
        Checkpoint {
            resume_sample: next * 16_000,
            next_segment_id: next,
            last_closed_end_sample: Some(next * 16_000 - 100),
            speakers: Vec::new(),
            vocabulary: None,
            continued: None,
        }
    }

    fn word_list() -> Vec<crate::VocabularyTerm> {
        vec![
            crate::VocabularyTerm {
                term: crate::Term {
                    text: "woorden".into(),
                    alternatives: Vec::new(),
                },
                from_segment: 0,
                until_segment: Some(3),
            },
            crate::VocabularyTerm {
                term: crate::Term {
                    text: "Notulist".into(),
                    alternatives: vec!["notulist".into()],
                },
                from_segment: 3,
                until_segment: None,
            },
        ]
    }

    #[test]
    fn older_checkpoints_read_with_the_configs_word_list() {
        let line = r#"{"type":"checkpoint","checkpoint":{"resume_sample":32000,"next_segment_id":2,"last_closed_end_sample":31900,"speakers":[]}}"#;
        let j = journal_segment_line(&segment(1, "een")) + line + "\n";
        let state = read_journal(&j);
        assert_eq!(state.checkpoint, Some(checkpoint(2)));
        assert_eq!(state.checkpoint.unwrap().vocabulary, None);
        // And a checkpoint without a list is written as it always was.
        assert_eq!(
            journal_checkpoint_line(&checkpoint(2)),
            line.to_string() + "\n"
        );
    }

    #[test]
    fn a_checkpoint_with_a_word_list_reads_back() {
        let with_list = Checkpoint {
            vocabulary: Some(word_list()),
            ..checkpoint(4)
        };
        let line = journal_checkpoint_line(&with_list);
        assert!(line.contains("\"vocabulary\""));
        assert!(line.contains("\"until_segment\":3"));
        let state = read_journal(&line);
        assert_eq!(state.checkpoint, Some(with_list));
    }

    #[test]
    fn a_checkpoint_without_the_list_after_one_with_it_keeps_the_list() {
        let mut j = journal_checkpoint_line(&Checkpoint {
            vocabulary: Some(word_list()),
            ..checkpoint(2)
        });
        j += &journal_segment_line(&segment(2, "twee"));
        j += &journal_checkpoint_line(&checkpoint(3));
        let state = read_journal(&j);
        assert_eq!(
            state.checkpoint,
            Some(Checkpoint {
                vocabulary: Some(word_list()),
                ..checkpoint(3)
            })
        );
        assert_eq!(state.segments, vec![segment(2, "twee")]);
    }

    #[test]
    fn reads_back_what_was_written() {
        let mut j = String::new();
        j += &journal_segment_line(&segment(1, "een"));
        j += &journal_checkpoint_line(&checkpoint(2));
        j += &journal_segment_line(&segment(2, "twee"));
        j += &journal_checkpoint_line(&checkpoint(3));
        let state = read_journal(&j);
        assert_eq!(state.checkpoint, Some(checkpoint(3)));
        assert_eq!(state.segments, vec![segment(1, "een"), segment(2, "twee")]);
    }

    #[test]
    fn a_line_cut_off_by_a_crash_is_skipped() {
        let mut j = journal_segment_line(&segment(1, "een"));
        j += &journal_checkpoint_line(&checkpoint(2));
        // The segment was written, its checkpoint only halfway: the segment is not covered.
        j += &journal_segment_line(&segment(2, "twee"));
        let half = journal_checkpoint_line(&checkpoint(3));
        j += &half[..half.len() / 2];
        let state = read_journal(&j);
        assert_eq!(state.checkpoint, Some(checkpoint(2)));
        assert_eq!(state.segments, vec![segment(1, "een")]);
    }

    #[test]
    fn no_checkpoint_means_start_over() {
        let state = read_journal(&journal_segment_line(&segment(1, "een")));
        assert_eq!(state.checkpoint, None);
        assert!(state.segments.is_empty());
        assert_eq!(read_journal("").checkpoint, None);
    }

    #[test]
    fn a_segment_written_again_keeps_its_latest_text() {
        let mut j = journal_segment_line(&segment(1, "een"));
        j += &journal_segment_line(&segment(1, "één"));
        j += &journal_checkpoint_line(&checkpoint(2));
        assert_eq!(read_journal(&j).segments, vec![segment(1, "één")]);
    }
}
