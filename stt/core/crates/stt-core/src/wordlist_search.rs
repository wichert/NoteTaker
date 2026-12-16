//! Searching a finished transcript for the words of its word lists (ADR 0010 section 2): words
//! added to a list after the text was written, and words added during a recording, in the part
//! said before they were added.
//!
//! It works like the search for the same mistake ([`crate::corrections::Correction`]), for many
//! words: the transcript is split into the model's pieces again, [`vocabulary::find`] runs over
//! each segment, and what only sounds like a word is checked against the audio with
//! [`ScoreJob`]s, by the final pass's rule (the word-list boost, half of it for a difference in
//! case only). Other spellings and alternatives need no scores.
//!
//! What it finds becomes suggestions of kind [`SuggestionKind::WordList`], never silent
//! changes: the person may have read the text already. Edited words are never proposed, and
//! dismissed suggestions are not made again.

use crate::corrections::{changes_words, tokenize};
use crate::language::SpokenLanguage;
use crate::suggestions::{text, StoredSuggestion, SuggestionKind, SuggestionVerdict};
use crate::vocabulary::{self, Fix, Pieces, ScoreCandidate, SequenceScores, Term};
use crate::{ScoreJob, Transcript, Word, SAMPLE_RATE};
use std::collections::HashMap;
use std::ops::Range;

/// A word to look for.
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct WordListSearchTerm {
    pub term: Term,
    /// Shown with what it finds (`StoredSuggestion::source`).
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub source: Option<String>,
    /// Only segments with a lower id are searched (a word added during the recording); None: all.
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub before_segment: Option<u64>,
}

/// A place a term may belong, before the keep rule.
#[derive(Clone, Debug)]
struct Found {
    first: usize,
    count: usize,
    new_text: String,
    source: Option<String>,
    /// Case only ("leiden" for "Leiden"): needs to come closer.
    strict: bool,
    /// None: another spelling or an alternative, kept without scores.
    candidate: Option<ScoreCandidate>,
    answered: bool,
    gain: Option<f32>,
    /// Its entry in `verdicts`.
    verdict: usize,
}

/// A search for a transcript's word-list words (see the module notes): answer [`Self::jobs`]
/// with [`Self::submit_scores`], then take [`Self::result`].
#[derive(Clone, Debug)]
pub struct WordListSearch {
    transcript: Transcript,
    words: Vec<Word>,
    found: Vec<Found>,
    jobs: Vec<ScoreJob>,
    /// Per job, the found items it scores, in candidate order.
    scoring: HashMap<u64, Vec<usize>>,
    boost: f32,
    verdicts: Vec<SuggestionVerdict>,
}

impl WordListSearch {
    /// Looks for `terms` in `transcript`. `pieces` are the speech model's tokens (without them
    /// only other spellings and alternatives are found); `boost` is the word-list boost
    /// (`CoreConfig::vocabulary_boost`); words sound alike by the sound key for `language`.
    pub fn new(
        transcript: Transcript,
        terms: Vec<WordListSearchTerm>,
        pieces: &Pieces,
        boost: f32,
        language: SpokenLanguage,
    ) -> Self {
        let words = transcript.words();
        let mut found: Vec<Found> = Vec::new();
        let mut jobs: Vec<ScoreJob> = Vec::new();
        let mut scoring: HashMap<u64, Vec<usize>> = HashMap::new();
        let mut verdicts: Vec<SuggestionVerdict> = Vec::new();
        // The gains are filled in by `verdicts`, once scored.
        let mut verdict = |old: &str, new: &str, at: &Range<usize>, why: &str| -> usize {
            verdicts.push(SuggestionVerdict {
                kind: SuggestionKind::WordList,
                old_text: old.to_string(),
                new_text: new.to_string(),
                first: Some(at.start as u32),
                count: at.len() as u32,
                gain: None,
                verdict: why.to_string(),
            });
            verdicts.len() - 1
        };
        let mut offset = 0;
        for seg in &transcript.segments {
            let seg_words: Vec<Word> = seg
                .sentences
                .iter()
                .flat_map(|s| s.words.iter().cloned())
                .collect();
            let here = offset;
            offset += seg_words.len();
            // The terms for this segment, and where each is in `terms`.
            let active: Vec<usize> = (0..terms.len())
                .filter(|&i| terms[i].before_segment.is_none_or(|b| seg.id < b))
                .collect();
            if active.is_empty() || seg_words.is_empty() {
                continue;
            }
            let subset: Vec<Term> = active.iter().map(|&i| terms[i].term.clone()).collect();
            let (hyp, tokens) = tokenize(&seg_words, pieces);
            let end_sample = (seg.end.max(0.0) * SAMPLE_RATE as f64).round() as u64;
            let fixes = vocabulary::find(&subset, pieces, &hyp, &tokens, end_sample, language);
            let mut job: Vec<usize> = Vec::new();
            for fix in fixes {
                let (range, term, candidate, strict) = match fix {
                    Fix::Spelling { words, term } => (words, term, None, false),
                    Fix::Score {
                        words,
                        term,
                        candidate,
                        strict,
                    } => (words, term, Some(candidate), strict),
                };
                let input = &terms[active[term]];
                let global = here + range.start..here + range.end;
                let old_text = text(&seg_words[range.clone()]);
                let mut copy = hyp.clone();
                vocabulary::replace(&mut copy, range.clone(), &input.term.text);
                let added = copy.len() + range.len() - hyp.len();
                let new_text = copy[range.start..range.start + added]
                    .iter()
                    .map(|w| w.word.text.as_str())
                    .collect::<Vec<_>>()
                    .join(" ");
                if seg_words[range.clone()].iter().any(|w| w.edited) {
                    verdict(&old_text, &new_text, &global, "edited words");
                    continue;
                }
                if !changes_words(&old_text, &new_text) {
                    verdict(&old_text, &new_text, &global, "no change");
                    continue;
                }
                if transcript
                    .dismissed
                    .iter()
                    .any(|d| d.old_text == old_text && d.new_text == new_text)
                {
                    verdict(&old_text, &new_text, &global, "dismissed before");
                    continue;
                }
                let why = if candidate.is_some() {
                    job.push(found.len());
                    "not scored"
                } else {
                    "kept"
                };
                let v = verdict(&old_text, &new_text, &global, why);
                found.push(Found {
                    first: global.start,
                    count: global.len(),
                    new_text,
                    source: input.source.clone(),
                    strict,
                    candidate,
                    answered: false,
                    gain: None,
                    verdict: v,
                });
            }
            if !job.is_empty() {
                let candidates: Vec<ScoreCandidate> = job
                    .iter()
                    .filter_map(|&i| found[i].candidate.clone())
                    .collect();
                let job_id = jobs.len() as u64;
                jobs.push(ScoreJob {
                    job_id,
                    segment_id: seg.id,
                    audio: vocabulary::job_audio(&candidates, end_sample),
                    candidates,
                });
                scoring.insert(job_id, job);
            }
        }
        WordListSearch {
            transcript,
            words,
            found,
            jobs,
            scoring,
            boost,
            verdicts,
        }
    }

    /// What the host has to score: one job per segment with words that sound like a term.
    pub fn jobs(&self) -> Vec<ScoreJob> {
        self.jobs.clone()
    }

    /// The host's scores for a job, as for [`crate::Core::submit_scores`]. Places the answer
    /// leaves out are not suggested.
    pub fn submit_scores(&mut self, job_id: u64, scores: &[Vec<SequenceScores>]) {
        let Some(items) = self.scoring.get(&job_id) else {
            return;
        };
        for (&i, answer) in items.iter().zip(scores) {
            let f = &mut self.found[i];
            if let Some(candidate) = &f.candidate {
                f.answered = true;
                f.gain = vocabulary::gain(candidate, answer);
            }
        }
    }

    /// How much worse than what was written a scored find may be and still be kept (the final
    /// pass's rule, `Core::apply_fixes`).
    fn needed(&self, f: &Found) -> f32 {
        if f.strict {
            -self.boost / 2.0
        } else {
            -self.boost
        }
    }

    /// The finds the keep rule takes, in word order: other spellings and alternatives always,
    /// scored ones above [`Self::needed`]; best first, without overlaps.
    fn kept(&self) -> Vec<usize> {
        let mut ranked: Vec<(usize, f32)> = self
            .found
            .iter()
            .enumerate()
            .filter_map(|(i, f)| match f.candidate {
                None => Some((i, f32::INFINITY)),
                Some(_) => f.gain.filter(|g| *g > self.needed(f)).map(|g| (i, g)),
            })
            .collect();
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
        let mut taken: Vec<usize> = Vec::new();
        for (i, _) in ranked {
            let f = &self.found[i];
            if taken.iter().all(|&j| {
                let o = &self.found[j];
                o.first + o.count <= f.first || f.first + f.count <= o.first
            }) {
                taken.push(i);
            }
        }
        taken.sort_by_key(|&i| self.found[i].first);
        taken
    }

    /// Of the kept finds, those that are new: not overlapping or repeating a word-list
    /// suggestion the transcript has already.
    fn additions(&self, kept: &[usize]) -> Vec<usize> {
        let earlier: Vec<(&StoredSuggestion, Option<Range<usize>>)> = self
            .transcript
            .suggestions
            .iter()
            .filter(|s| s.kind == SuggestionKind::WordList)
            .map(|s| (s, self.transcript.locate(&self.words, s)))
            .collect();
        kept.iter()
            .copied()
            .filter(|&i| {
                let f = &self.found[i];
                let start = self.words[f.first].start;
                let old = text(&self.words[f.first..f.first + f.count]);
                !earlier.iter().any(|(s, at)| {
                    let overlaps = at
                        .as_ref()
                        .is_some_and(|r| r.start < f.first + f.count && f.first < r.end);
                    let repeats = (s.start - start).abs() < 0.005
                        && s.old_text == old
                        && s.new_text == f.new_text;
                    overlaps || repeats
                })
            })
            .collect()
    }

    /// Every find and what became of it, in the order they were made.
    pub fn verdicts(&self) -> Vec<SuggestionVerdict> {
        let kept = self.kept();
        let mut marks = vec![(false, false); self.found.len()];
        for &i in &kept {
            marks[i].0 = true;
        }
        for i in self.additions(&kept) {
            marks[i].1 = true;
        }
        let mut out = self.verdicts.clone();
        for (f, (kept, added)) in self.found.iter().zip(marks) {
            let v = &mut out[f.verdict];
            v.gain = f.gain;
            v.verdict = if added {
                "kept"
            } else if kept {
                "already suggested"
            } else if f.candidate.is_none() {
                "overlaps another"
            } else if !f.answered {
                "not scored"
            } else {
                match f.gain {
                    Some(g) if g > self.needed(f) => "overlaps another",
                    Some(_) => "audio disagrees",
                    // The host skips words the model finds implausible there (ParakeetScorer).
                    None => "implausible",
                }
            }
            .to_string();
        }
        out
    }

    /// The transcript with what was found added to its suggestions (ADR 0010): a find already
    /// suggested, or overlapping a word-list suggestion, is left out; a language-model or name
    /// suggestion it overlaps is replaced (this one is checked against the audio by a tighter
    /// rule, for a word a person put on a list). New ones are numbered after the others.
    pub fn result(&self) -> Transcript {
        let mut t = self.transcript.clone();
        let added = self.additions(&self.kept());
        if added.is_empty() {
            return t;
        }
        let next = t.suggestions.iter().map(|s| s.id).max().unwrap_or(0) + 1;
        let ranges: Vec<Range<usize>> = added
            .iter()
            .map(|&i| self.found[i].first..self.found[i].first + self.found[i].count)
            .collect();
        let replaced: Vec<bool> = t
            .suggestions
            .iter()
            .map(|s| {
                s.kind != SuggestionKind::WordList
                    && self.transcript.locate(&self.words, s).is_some_and(|at| {
                        ranges.iter().any(|r| r.start < at.end && at.start < r.end)
                    })
            })
            .collect();
        let mut replaced = replaced.into_iter();
        t.suggestions.retain(|_| !replaced.next().unwrap_or(false));
        t.suggestions
            .extend(added.iter().enumerate().map(|(n, &i)| {
                let f = &self.found[i];
                StoredSuggestion {
                    id: next + n as u32,
                    start: self.words[f.first].start,
                    old_text: text(&self.words[f.first..f.first + f.count]),
                    new_text: f.new_text.clone(),
                    kind: SuggestionKind::WordList,
                    source: f.source.clone(),
                }
            }));
        t.suggestions.sort_by(|a, b| a.start.total_cmp(&b.start));
        t
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::synth::fake_scores;
    use crate::transcript::tests::sentence;
    use crate::{Segment, SegmentStatus};

    fn transcript(sentences: &[&str]) -> Transcript {
        let mut t = Transcript::empty(sentences.len() as f64 * 4.0);
        t.segments = sentences
            .iter()
            .enumerate()
            .map(|(i, s)| {
                let start = i as f64 * 4.0;
                Segment {
                    id: i as u64,
                    start,
                    end: start + 3.5,
                    status: SegmentStatus::Final,
                    sentences: vec![sentence(s, start, start + 3.0)],
                }
            })
            .collect();
        t
    }

    fn pieces() -> Pieces {
        let mut list: Vec<String> = ["<unk>", " ", ".", ",", "-"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        list.extend(
            ('a'..='z')
                .chain('A'..='Z')
                .chain("ïë".chars())
                .map(String::from),
        );
        Pieces::new(&list)
    }

    fn term(text: &str, alternatives: &[&str]) -> WordListSearchTerm {
        WordListSearchTerm {
            term: Term {
                text: text.into(),
                alternatives: alternatives.iter().map(|a| a.to_string()).collect(),
            },
            source: None,
            before_segment: None,
        }
    }

    /// A Dutch search with the word-list boost.
    fn search(t: Transcript, terms: Vec<WordListSearchTerm>) -> WordListSearch {
        WordListSearch::new(t, terms, &pieces(), 4.0, SpokenLanguage::Nl)
    }

    /// Answers every job with `answer` for each candidate.
    fn answer(s: &mut WordListSearch, answer: impl Fn(&ScoreCandidate) -> Vec<SequenceScores>) {
        for job in s.jobs() {
            let scores: Vec<_> = job.candidates.iter().map(&answer).collect();
            s.submit_scores(job.job_id, &scores);
        }
    }

    /// Scores in which the term's forms are `gain` better than what was written.
    fn with_gain(c: &ScoreCandidate, gain: f32) -> Vec<SequenceScores> {
        let frames = (c.end_sample - c.start_sample).div_ceil(1_280) as usize;
        c.sequences
            .iter()
            .enumerate()
            .map(|(i, seq)| {
                let width = seq.len() + 1;
                let emit = if i == 0 { 0.0 } else { gain / seq.len() as f32 };
                SequenceScores {
                    emit: vec![emit; frames * width],
                    blank: vec![0.0; frames * width],
                }
            })
            .collect()
    }

    fn found(t: &Transcript) -> Vec<(String, String)> {
        t.suggestions()
            .into_iter()
            .map(|s| (s.old_text, s.new_text))
            .collect()
    }

    fn pair(old: &str, new: &str) -> (String, String) {
        (old.to_string(), new.to_string())
    }

    #[test]
    fn word_list_spellings_are_suggested_without_scores() {
        let t = transcript(&["we hebben met fluid audio gewerkt."]);
        let s = WordListSearch::new(
            t,
            vec![term("FluidAudio", &["fluid audio"])],
            &Pieces::new(&[]),
            4.0,
            SpokenLanguage::Nl,
        );
        assert!(s.jobs().is_empty());
        let t = s.result();
        assert_eq!(found(&t), [pair("fluid audio", "FluidAudio")]);
        let list = t.suggestions();
        assert_eq!(list[0].kind, SuggestionKind::WordList);
        assert_eq!((list[0].first, list[0].count), (3, 2));
        // The words themselves are not changed.
        assert_eq!(t.words()[3].text, "fluid");
        // With pieces too, nothing to score for it.
        let s = search(
            transcript(&["we hebben met fluid audio gewerkt."]),
            vec![term("FluidAudio", &["fluid audio"])],
        );
        assert_eq!(
            found(&s.result()),
            [pair("fluid audio", "FluidAudio")],
            "{:?}",
            s.verdicts()
        );
    }

    #[test]
    fn word_list_sound_alikes_are_kept_by_the_final_pass_rule() {
        let t = transcript(&["dat zijn mooie woorden."]);
        for (prefer_written, kept) in [(false, true), (true, false)] {
            let mut s = search(t.clone(), vec![term("worden", &[])]);
            assert_eq!(s.jobs().len(), 1);
            answer(&mut s, |c| fake_scores(c, prefer_written));
            let got = found(&s.result());
            if kept {
                assert_eq!(got, [pair("woorden.", "worden.")], "{:?}", s.verdicts());
            } else {
                assert!(got.is_empty(), "{got:?}");
                assert!(s.verdicts().iter().all(|v| v.verdict != "kept"));
            }
        }
        // Within the boost (4), not beyond it.
        for (gain, kept) in [(-3.0, true), (-5.0, false)] {
            let mut s = search(t.clone(), vec![term("worden", &[])]);
            answer(&mut s, |c| with_gain(c, gain));
            assert_eq!(!found(&s.result()).is_empty(), kept, "gain {gain}");
        }
        // Case only is strict: within half the boost.
        let t = transcript(&["de mensen leiden het."]);
        for (gain, kept) in [(-1.0, true), (-3.0, false)] {
            let mut s = search(t.clone(), vec![term("Leiden", &[])]);
            assert_eq!(s.jobs().len(), 1);
            answer(&mut s, |c| with_gain(c, gain));
            let got = found(&s.result());
            assert_eq!(!got.is_empty(), kept, "gain {gain}: {got:?}");
            if kept {
                assert_eq!(got, [pair("leiden", "Leiden")]);
            }
        }
    }

    #[test]
    fn a_word_list_search_stops_before_the_first_segment() {
        let t = transcript(&[
            "de eerste woorden.",
            "de tweede woorden.",
            "de derde woorden.",
            "de vierde woorden.",
        ]);
        let mut midway = term("worden", &[]);
        midway.before_segment = Some(2);
        let mut s = search(t, vec![midway]);
        assert!(s.jobs().iter().all(|j| j.segment_id < 2));
        answer(&mut s, |c| fake_scores(c, false));
        let t = s.result();
        let firsts: Vec<u32> = t.suggestions().iter().map(|s| s.first).collect();
        assert_eq!(firsts, [2, 5]);
    }

    #[test]
    fn edited_and_dismissed_words_are_never_suggested_by_a_word_list() {
        let mut t = transcript(&[
            "met fluid audio gewerkt.",
            "nog eens fluid audio.",
            "dat zijn woorden.",
        ]);
        // A person wrote "fluid audio" in the first sentence.
        t.edit_words(1, 2, "fluid audio");
        t.dismissed.push(crate::suggestions::DismissedSuggestion {
            old_text: "woorden.".into(),
            new_text: "worden.".into(),
        });
        let mut s = search(
            t,
            vec![term("FluidAudio", &["fluid audio"]), term("worden", &[])],
        );
        answer(&mut s, |c| fake_scores(c, false));
        assert_eq!(found(&s.result()), [pair("fluid audio.", "FluidAudio.")]);
        let why = |v: &str| s.verdicts().iter().any(|x| x.verdict == v);
        assert!(
            why("edited words") && why("dismissed before"),
            "{:?}",
            s.verdicts()
        );
    }

    #[test]
    fn word_list_suggestions_are_added_to_the_others() {
        let mut t = transcript(&[
            "de deadline van maar.",
            "dat zijn woorden.",
            "het huis is grood.",
        ]);
        t.suggestions = vec![
            StoredSuggestion {
                id: 4,
                start: t.words()[3].start,
                old_text: "maar.".into(),
                new_text: "maart.".into(),
                kind: SuggestionKind::Model,
                source: None,
            },
            StoredSuggestion {
                id: 7,
                start: t.words()[6].start,
                old_text: "woorden.".into(),
                new_text: "woord.".into(),
                kind: SuggestionKind::Model,
                source: None,
            },
        ];
        let terms = vec![term("worden", &[]), term("groot", &[])];
        let mut s = search(t, terms.clone());
        answer(&mut s, |c| fake_scores(c, false));
        let t = s.result();
        let list = t.suggestions();
        let got: Vec<(&str, SuggestionKind)> =
            list.iter().map(|s| (s.new_text.as_str(), s.kind)).collect();
        assert_eq!(
            got,
            [
                ("maart.", SuggestionKind::Model),
                ("worden.", SuggestionKind::WordList),
                ("groot.", SuggestionKind::WordList),
            ]
        );
        let ids: Vec<u32> = list.iter().map(|s| s.id).collect();
        assert_eq!(ids[0], 4);
        assert!(ids[1] > 7 && ids[2] > 7 && ids[1] != ids[2], "{ids:?}");
        // A second run adds nothing.
        let mut again = search(t.clone(), terms);
        answer(&mut again, |c| fake_scores(c, false));
        assert_eq!(again.result(), t);
        assert!(again
            .verdicts()
            .iter()
            .any(|v| v.verdict == "already suggested"));
    }

    #[test]
    fn a_word_list_suggestion_says_where_its_word_comes_from() {
        let mut fluid = term("FluidAudio", &["fluid audio"]);
        fluid.source = Some("document:agenda.pdf".into());
        let s = search(transcript(&["met fluid audio gewerkt."]), vec![fluid]);
        let t = s.result();
        assert_eq!(
            t.suggestions[0].source.as_deref(),
            Some("document:agenda.pdf")
        );
        let json = t.to_json();
        assert!(json.contains("\"source\": \"document:agenda.pdf\""));
        assert!(json.contains("\"kind\": \"word_list\""));
        let back = Transcript::from_json(&json).unwrap();
        assert_eq!(
            back,
            Transcript {
                schema_version: 3,
                ..t
            }
        );
        assert_eq!(
            back.suggestions()[0].source.as_deref(),
            Some("document:agenda.pdf")
        );
    }

    #[test]
    fn an_english_word_list_search_uses_the_english_sound_key() {
        // "Lea" sounds like "Leigh" in English; the Dutch key keeps them apart.
        let t = transcript(&["then Lea went home."]);
        let dutch = search(t.clone(), vec![term("Leigh", &[])]);
        assert!(dutch.jobs().is_empty() && dutch.result().suggestions.is_empty());
        let mut s = WordListSearch::new(
            t,
            vec![term("Leigh", &[])],
            &pieces(),
            4.0,
            SpokenLanguage::En,
        );
        assert_eq!(s.jobs().len(), 1);
        answer(&mut s, |c| fake_scores(c, false));
        assert_eq!(found(&s.result()), [pair("Lea", "Leigh")]);
    }
}
