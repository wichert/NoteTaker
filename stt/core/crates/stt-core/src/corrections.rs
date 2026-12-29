//! Fixing words by hand, and finding the same mistake elsewhere in a recording (ADR 0006).
//!
//! Words are addressed by their place among all of a transcript's words, in order (segments,
//! sentences, words): the order [`Transcript::paragraphs`] shows them in.
//!
//! A fix ("the words at 12–13 should be FluidAudio") is a [`Correction`]. It finds the other
//! places that may need the same fix: the same words, and words that sound like the fix or the
//! mistake. The second kind is checked against the audio with the M4 scoring round trip
//! ([`ScoreJob`], answered by the host). Words a person wrote or accepted are marked
//! [`Word::edited`] and are never proposed again.

use crate::language::SpokenLanguage;
use crate::text::build_sentences;
use crate::vocabulary::{self, Fix, HypWord, Pieces, ScoreCandidate, SequenceScores, Term};
use crate::{ScoreJob, Sentence, Token, Transcript, Word, SAMPLE_RATE};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ops::Range;

/// Words of context on each side of a proposal.
const CONTEXT_WORDS: usize = 4;

/// Where each word is: (segment, sentence, word) for every word, in order.
pub(crate) fn positions(t: &Transcript) -> Vec<(usize, usize, usize)> {
    let mut out = Vec::new();
    for (g, seg) in t.segments.iter().enumerate() {
        for (s, sentence) in seg.sentences.iter().enumerate() {
            out.extend((0..sentence.words.len()).map(|w| (g, s, w)));
        }
    }
    out
}

/// `text` as words over the time of `old`: one for one if the counts match, otherwise spread
/// over the whole span by length. All marked edited.
fn edited_words(old: &[Word], text: &str) -> Vec<Word> {
    let parts: Vec<&str> = text.split_whitespace().collect();
    if parts.len() == old.len() {
        return parts
            .iter()
            .zip(old)
            .map(|(p, w)| Word {
                text: p.to_string(),
                confidence: 1.0,
                edited: true,
                ..w.clone()
            })
            .collect();
    }
    let (start, end) = match (old.first(), old.last()) {
        (Some(a), Some(b)) => (a.start, b.end),
        _ => return Vec::new(),
    };
    let total = parts
        .iter()
        .map(|p| p.chars().count())
        .sum::<usize>()
        .max(1);
    let mut at = start;
    let n = parts.len();
    parts
        .iter()
        .enumerate()
        .map(|(i, p)| {
            let len = (end - start) * p.chars().count() as f64 / total as f64;
            let w = Word {
                text: p.to_string(),
                start: at,
                end: if i + 1 == n { end } else { at + len },
                confidence: 1.0,
                edited: true,
            };
            at += len;
            w
        })
        .collect()
}

impl Transcript {
    /// Replaces `count` words from word `first` with `text`, as a person's edit: the new words
    /// take the old ones' time and are marked edited. An empty `text` removes the words. The
    /// sentences around the edit are rebuilt (keeping their speakers; the new words are the first
    /// replaced word's speaker's); the rest stay as they are.
    /// Suggestions on the words it changes are resolved: forgotten, as the person has written
    /// them. Returns false (and changes nothing) for a range outside the transcript.
    pub fn edit_words(&mut self, first: usize, count: usize, text: &str) -> bool {
        let at = positions(self);
        if count == 0 || first + count > at.len() {
            return false;
        }
        let span = &at[first..first + count];
        let old: Vec<Word> = span
            .iter()
            .map(|&(g, s, w)| self.segments[g].sentences[s].words[w].clone())
            .collect();
        let (g0, s0, w0) = span[0];
        let speaker = self.segments[g0].sentences[s0].speaker;
        let mut new = Some(edited_words(&old, text));
        // Per segment touched: the run of sentences touched, as words with their speakers.
        let mut segments: Vec<usize> = span.iter().map(|p| p.0).collect();
        segments.dedup();
        for g in segments {
            let touched: Vec<usize> = span.iter().filter(|p| p.0 == g).map(|p| p.1).collect();
            let (lo, hi) = (touched[0], touched[touched.len() - 1]);
            let mut words: Vec<(Word, Option<u32>)> = Vec::new();
            for (s, sentence) in self.segments[g].sentences[lo..=hi].iter().enumerate() {
                let s = lo + s;
                for (w, word) in sentence.words.iter().enumerate() {
                    if span.contains(&(g, s, w)) {
                        if (g, s, w) == (g0, s0, w0) {
                            if let Some(new) = new.take() {
                                words.extend(new.into_iter().map(|w| (w, speaker)));
                            }
                        }
                    } else {
                        words.push((word.clone(), sentence.speaker));
                    }
                }
            }
            // Per speaker, so a sentence never runs on into another speaker's words.
            let mut rebuilt = Vec::new();
            for run in words.chunk_by(|a, b| a.1 == b.1) {
                let sentences = build_sentences(run.iter().map(|w| w.0.clone()).collect());
                rebuilt.extend(sentences.into_iter().map(|s| Sentence {
                    speaker: run[0].1,
                    ..s
                }));
            }
            self.segments[g].sentences.splice(lo..=hi, rebuilt);
        }
        self.refresh_speakers();
        self.prune_suggestions();
        true
    }

    /// All words, in order (see the module notes on addressing).
    pub fn words(&self) -> Vec<Word> {
        self.segments
            .iter()
            .flat_map(|s| &s.sentences)
            .flat_map(|s| s.words.iter().cloned())
            .collect()
    }
}

/// A person's fix: words `first..first + count` become `text`. `wrong` and `right` are the part
/// they selected and what they typed for it (without the rest of a partly selected word or its
/// punctuation): the search looks for `wrong`, and for words that sound like either.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Edit {
    pub first: u32,
    pub count: u32,
    pub text: String,
    pub wrong: String,
    pub right: String,
}

/// A place that may need the same fix.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Proposal {
    /// For [`Correction::apply`].
    pub id: u32,
    /// The words, by place (see the module notes).
    pub first: u32,
    pub count: u32,
    pub old_text: String,
    pub new_text: String,
    pub start: f64,
    pub end: f64,
    /// A few words before and after, to show it in context.
    pub before: String,
    pub after: String,
    /// The same words as the fixed ones (or another spelling of the fix): no doubt, so checked.
    pub same: bool,
    /// Suggested to apply: the same words, or what the audio favors.
    pub checked: bool,
}

/// What was found at a place, before scoring.
#[derive(Clone, Debug)]
struct Found {
    first: usize,
    count: usize,
    new_text: String,
    same: bool,
    /// Case only ("leiden" for "Leiden"): needs to come closer.
    strict: bool,
    candidate: Option<ScoreCandidate>,
    gain: Option<f32>,
    segment: usize,
}

/// One fix and the other places it may apply to.
#[derive(Clone, Debug)]
pub struct Correction {
    transcript: Transcript,
    first: usize,
    count: usize,
    text: String,
    found: Vec<Found>,
    jobs: Vec<ScoreJob>,
    /// Per job, the found items it scores, in candidate order.
    scoring: HashMap<u64, Vec<usize>>,
    boost: f32,
    /// The fix is a short word: it sounds like many ordinary words ("kan", "Kan"), so what
    /// only sounds like it is never checked by default.
    short: bool,
    /// The fixed words are at many places: probably an ordinary word, right at most of them, so
    /// the same words are not checked by default either.
    common: bool,
}

/// How much worse (natural log) than what was written a fix may score elsewhere and still be
/// proposed. Looser than a word list's 4: the person just said the words occur in this
/// recording, and a proposal is only checked when the audio favors it. On FLEURS-nl, 6 finds
/// more places misheard differently than 4 and no more false ones (`eval/correct.py`).
pub const BOOST: f32 = 6.0;

/// Up to this many letters, a fix is a short word (see [`Correction`]).
const SHORT_WORD: usize = 3;
/// More of the same words than this, and more than [`COMMON_SHARE`] of all words, are common.
const COMMON_PLACES: usize = 10;
const COMMON_SHARE: f64 = 0.005;

/// Text without sentence punctuation: the words, each without punctuation around it, so a
/// hyphen, an apostrophe or a space between words still counts.
pub fn spelling(s: &str) -> String {
    s.split_whitespace()
        .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric()))
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

/// A fix that changes more than punctuation (see [`spelling`]): one worth looking for elsewhere,
/// and remembering.
pub fn changes_words(wrong: &str, right: &str) -> bool {
    let right = spelling(right);
    !right.is_empty() && right != spelling(wrong)
}

impl Correction {
    /// The person's fix (see [`Edit`]). `boost` is how much worse (natural log) than what was
    /// written the fix may score at another place and still be proposed (the word-list boost, 4).
    /// Words sound like the fix by the sound key for `language`.
    pub fn new(
        transcript: Transcript,
        edit: &Edit,
        pieces: &Pieces,
        boost: f32,
        language: SpokenLanguage,
    ) -> Self {
        let (first, count, text) = (edit.first as usize, edit.count as usize, edit.text.as_str());
        let (wrong, right) = (edit.wrong.as_str(), edit.right.as_str());
        let mut c = Correction {
            transcript,
            first,
            count,
            text: text.to_string(),
            found: Vec::new(),
            jobs: Vec::new(),
            scoring: HashMap::new(),
            boost,
            short: right.chars().filter(|c| c.is_alphanumeric()).count() <= SHORT_WORD,
            common: false,
        };
        // Punctuation around the words ("Wils," to "Wales,") is not part of what to look for.
        let edges = |c: char| !c.is_alphanumeric();
        let right = right.trim_matches(edges);
        let wrong = wrong.trim_matches(edges);
        // A fix of punctuation only has nothing to look for.
        if !changes_words(wrong, right) {
            return c;
        }
        // A fix of case only ("leiden" → "Leiden") does not make the same words a mistake
        // elsewhere: there the audio decides, as for a word list.
        let case_only = spelling(wrong).to_lowercase() == spelling(right).to_lowercase();
        let terms = [Term {
            text: right.to_string(),
            alternatives: if spelling(wrong).is_empty() || case_only {
                Vec::new()
            } else {
                vec![wrong.to_string()]
            },
        }];
        let fixed = first..first + count;
        let mut offset = 0;
        for (g, seg) in c.transcript.segments.iter().enumerate() {
            let words: Vec<Word> = seg
                .sentences
                .iter()
                .flat_map(|s| s.words.iter().cloned())
                .collect();
            let here = offset..offset + words.len();
            offset += words.len();
            if words.is_empty() {
                continue;
            }
            let (hyp, tokens) = tokenize(&words, pieces);
            let end_sample = (seg.end.max(0.0) * SAMPLE_RATE as f64).round() as u64;
            let fixes = vocabulary::find(&terms, pieces, &hyp, &tokens, end_sample, language);
            let mut job: Vec<usize> = Vec::new();
            for fix in fixes {
                let (range, candidate, strict) = match fix {
                    Fix::Spelling { words, .. } => (words, None, false),
                    Fix::Score {
                        words,
                        candidate,
                        strict,
                        ..
                    } => (words, Some(candidate), strict),
                };
                let global = here.start + range.start..here.start + range.end;
                let overlaps = global.start < fixed.end && fixed.start < global.end;
                if overlaps || words[range.clone()].iter().any(|w| w.edited) {
                    continue;
                }
                let mut copy = hyp.clone();
                vocabulary::replace(&mut copy, range.clone(), right);
                let added = copy.len() + range.len() - hyp.len();
                let new_text = copy[range.start..range.start + added]
                    .iter()
                    .map(|w| w.word.text.as_str())
                    .collect::<Vec<_>>()
                    .join(" ");
                let same = candidate.is_none();
                if same {
                    c.found.push(Found {
                        first: global.start,
                        count: global.len(),
                        new_text,
                        same,
                        strict,
                        candidate: None,
                        gain: None,
                        segment: g,
                    });
                } else {
                    job.push(c.found.len());
                    c.found.push(Found {
                        first: global.start,
                        count: global.len(),
                        new_text,
                        same,
                        strict,
                        candidate,
                        gain: None,
                        segment: g,
                    });
                }
            }
            if !job.is_empty() {
                let candidates: Vec<ScoreCandidate> = job
                    .iter()
                    .filter_map(|&i| c.found[i].candidate.clone())
                    .collect();
                let job_id = c.jobs.len() as u64;
                let audio = vocabulary::job_audio(&candidates, end_sample);
                c.scoring.insert(job_id, job);
                c.jobs.push(ScoreJob {
                    job_id,
                    segment_id: seg.id,
                    audio,
                    candidates,
                });
            }
        }
        let common = |n: usize| n > COMMON_PLACES && n as f64 > COMMON_SHARE * offset as f64;
        if case_only && common(c.found.len()) {
            // An ordinary word written with a capital here ("van" → "Van"): elsewhere it is
            // right, and scoring every place would take long.
            c.found.clear();
            c.jobs.clear();
            c.scoring.clear();
        }
        c.common = common(c.found.iter().filter(|f| f.same).count());
        c
    }

    /// What the host has to score: one job per segment with words that sound like the fix.
    pub fn jobs(&self) -> Vec<ScoreJob> {
        self.jobs.clone()
    }

    /// The host's answer to a job, as for [`crate::Core::submit_scores`]. An empty answer
    /// (nothing worth scoring) leaves those places out.
    pub fn submit_scores(&mut self, job_id: u64, scores: &[Vec<SequenceScores>]) {
        let Some(items) = self.scoring.get(&job_id) else {
            return;
        };
        for (&i, answer) in items.iter().zip(scores) {
            if let Some(candidate) = &self.found[i].candidate {
                self.found[i].gain = vocabulary::gain(candidate, answer);
            }
        }
    }

    /// The other places, in time order. Where two overlap, the same words win, then the better
    /// score.
    pub fn proposals(&self) -> Vec<Proposal> {
        let needed = |f: &Found| {
            if f.strict {
                -self.boost / 2.0
            } else {
                -self.boost
            }
        };
        let mut ranked: Vec<(usize, f32)> = self
            .found
            .iter()
            .enumerate()
            .filter_map(|(i, f)| {
                if f.same {
                    Some((i, f32::INFINITY))
                } else {
                    f.gain.filter(|g| *g > needed(f)).map(|g| (i, g))
                }
            })
            .collect();
        ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
        let mut taken: Vec<(usize, f32)> = Vec::new();
        for (i, g) in ranked {
            let f = &self.found[i];
            let r = f.first..f.first + f.count;
            if taken.iter().all(|(j, _)| {
                let o = &self.found[*j];
                o.segment != f.segment || o.first + o.count <= r.start || r.end <= o.first
            }) {
                taken.push((i, g));
            }
        }
        let words = self.transcript.words();
        let text = |r: Range<usize>| {
            words[r]
                .iter()
                .map(|w| w.text.as_str())
                .collect::<Vec<_>>()
                .join(" ")
        };
        let mut out: Vec<Proposal> = taken
            .into_iter()
            .map(|(i, g)| {
                let f = &self.found[i];
                let end = f.first + f.count;
                Proposal {
                    id: i as u32,
                    first: f.first as u32,
                    count: f.count as u32,
                    old_text: text(f.first..end),
                    new_text: f.new_text.clone(),
                    start: words[f.first].start,
                    end: words[end - 1].end,
                    before: text(f.first.saturating_sub(CONTEXT_WORDS)..f.first),
                    after: text(end..(end + CONTEXT_WORDS).min(words.len())),
                    same: f.same,
                    checked: if f.same {
                        !self.common
                    } else {
                        g > 0.0 && !self.short && !self.common
                    },
                }
            })
            .collect();
        out.sort_by(|a, b| a.start.total_cmp(&b.start));
        out
    }

    /// The transcript with the fix and the `accepted` proposals written, all marked edited.
    pub fn apply(&self, accepted: &[u32]) -> Transcript {
        let mut edits: Vec<(usize, usize, String)> =
            vec![(self.first, self.count, self.text.clone())];
        let proposals = self.proposals();
        for p in proposals.iter().filter(|p| accepted.contains(&p.id)) {
            edits.push((p.first as usize, p.count as usize, p.new_text.clone()));
        }
        // From the end, so earlier places stay where they are.
        edits.sort_by_key(|e| std::cmp::Reverse(e.0));
        let mut t = self.transcript.clone();
        for (first, count, text) in edits {
            t.edit_words(first, count, &text);
        }
        t
    }
}

/// Written words as engine tokens, for scoring: each word split into the model's pieces as the
/// model splits it (BPE by merge order, see [`Pieces::encode`]). A word with a character the
/// model has no piece for gets no tokens.
pub(crate) fn tokenize(words: &[Word], pieces: &Pieces) -> (Vec<HypWord>, Vec<Token>) {
    let mut hyp = Vec::with_capacity(words.len());
    let mut tokens: Vec<Token> = Vec::new();
    for w in words {
        let from = tokens.len();
        if let Some(ids) = pieces.encode(&w.text) {
            let n = ids.len().max(1) as f64;
            let step = (w.end - w.start) / n;
            for (k, id) in ids.iter().enumerate() {
                if let Some(text) = pieces.text(*id) {
                    tokens.push(Token {
                        text: text.to_string(),
                        start: w.start + k as f64 * step,
                        end: w.start + (k + 1) as f64 * step,
                        confidence: w.confidence,
                    });
                }
            }
        }
        hyp.push(HypWord {
            word: w.clone(),
            tokens: from..tokens.len(),
        });
    }
    (hyp, tokens)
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
                let mut sentence = sentence(s, start, start + 3.0);
                sentence.speaker = Some(i as u32 % 2 + 1);
                Segment {
                    id: i as u64,
                    start,
                    end: start + 3.5,
                    status: SegmentStatus::Final,
                    sentences: vec![sentence],
                }
            })
            .collect();
        t.refresh_speakers();
        t
    }

    fn pieces() -> Pieces {
        let mut list: Vec<String> = ["<unk>", " ", ".", ","]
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

    /// A Dutch fix's search.
    fn correction(t: Transcript, edit: &Edit, pieces: &Pieces, boost: f32) -> Correction {
        Correction::new(t, edit, pieces, boost, SpokenLanguage::Nl)
    }

    fn edit(first: u32, count: u32, text: &str, wrong: &str, right: &str) -> Edit {
        Edit {
            first,
            count,
            text: text.into(),
            wrong: wrong.into(),
            right: right.into(),
        }
    }

    fn texts(t: &Transcript) -> Vec<String> {
        t.segments
            .iter()
            .flat_map(|s| &s.sentences)
            .map(|s| s.text.clone())
            .collect()
    }

    #[test]
    fn an_edit_keeps_times_and_speakers_and_locks_the_words() {
        let mut t = transcript(&["met fluid audio gewerkt.", "de deadline van maar."]);
        assert!(t.edit_words(1, 2, "FluidAudio"));
        assert_eq!(
            texts(&t),
            ["met FluidAudio gewerkt.", "de deadline van maar."]
        );
        let s = &t.segments[0].sentences[0];
        assert_eq!(s.speaker, Some(1));
        assert!(s.words[1].edited && !s.words[0].edited && !s.words[2].edited);
        // The new word spans the two old ones.
        assert_eq!((s.words[1].start, s.words[1].end), (0.75, 2.25));
        // Word 7 is "maar.": the person writes the full stop too.
        assert!(t.edit_words(6, 1, "maart."));
        assert_eq!(texts(&t)[1], "de deadline van maart.");
        assert!(!t.edit_words(6, 9, "x"));
    }

    #[test]
    fn an_edit_that_adds_a_full_stop_splits_the_sentence() {
        let mut t = transcript(&["ja dat klopt wel"]);
        assert!(t.edit_words(1, 1, "ja. Dat"));
        assert_eq!(texts(&t), ["ja ja.", "Dat klopt wel"]);
        assert!(t.segments[0].sentences.iter().all(|s| s.speaker == Some(1)));
    }

    #[test]
    fn an_edit_over_a_change_of_speaker_leaves_the_other_words_their_speaker() {
        let mut t = transcript(&["de ja."]);
        let mut other = sentence("x ja.", 3.0, 3.5);
        other.speaker = Some(3);
        t.segments[0].sentences.push(other);
        t.refresh_speakers();
        let last = t.words()[3].clone();
        // The new words are the first speaker's; the last "ja." stays the other's.
        assert!(t.edit_words(0, 3, "A13 A3 A11"));
        let got: Vec<(Option<u32>, &str)> = t.segments[0]
            .sentences
            .iter()
            .map(|s| (s.speaker, s.text.as_str()))
            .collect();
        assert_eq!(got, [(Some(1), "A13 A3 A11"), (Some(3), "ja.")]);
        assert_eq!(t.words()[3], last);
        assert_eq!(t.speakers.iter().map(|s| s.id).collect::<Vec<_>>(), [1, 3]);
    }

    #[test]
    fn old_transcripts_read_unlocked_and_unlocked_words_are_not_stored() {
        let t = transcript(&["met fluid audio gewerkt."]);
        let json = t.to_json();
        assert!(!json.contains("edited"));
        let mut t = Transcript::from_json(&json).unwrap();
        assert!(t.words().iter().all(|w| !w.edited));
        t.edit_words(0, 1, "Met");
        let back = Transcript::from_json(&t.to_json()).unwrap();
        assert!(back.words()[0].edited);
    }

    #[test]
    fn the_same_words_elsewhere_are_proposed_and_checked() {
        let t = transcript(&[
            "met fluid audio gewerkt.",
            "Fluid audio, in de zaal.",
            "de fluid versie.",
        ]);
        let c = correction(
            t,
            &edit(1, 2, "FluidAudio", "fluid audio", "FluidAudio"),
            &Pieces::new(&[]),
            4.0,
        );
        let p = c.proposals();
        assert_eq!(p.len(), 1);
        assert_eq!((p[0].first, p[0].count), (4, 2));
        assert_eq!(p[0].old_text, "Fluid audio,");
        assert_eq!(p[0].new_text, "FluidAudio,");
        assert_eq!(p[0].before, "met fluid audio gewerkt.");
        assert!(p[0].same && p[0].checked);
        let fixed = c.apply(&[p[0].id]);
        assert_eq!(
            texts(&fixed),
            [
                "met FluidAudio gewerkt.",
                "FluidAudio, in de zaal.",
                "de fluid versie."
            ]
        );
    }

    #[test]
    fn words_that_sound_alike_are_proposed_when_the_audio_favors_the_fix() {
        let t = transcript(&["met fluid audio gewerkt.", "de fluïde audio versie."]);
        for (prefer_written, proposed) in [(false, true), (true, false)] {
            let mut c = correction(
                t.clone(),
                &edit(1, 2, "FluidAudio", "fluid audio", "FluidAudio"),
                &pieces(),
                4.0,
            );
            let jobs = c.jobs();
            assert_eq!(jobs.len(), 1);
            assert_eq!(jobs[0].segment_id, 1);
            for job in &jobs {
                let scores: Vec<_> = job
                    .candidates
                    .iter()
                    .map(|x| fake_scores(x, prefer_written))
                    .collect();
                c.submit_scores(job.job_id, &scores);
            }
            let p = c.proposals();
            assert_eq!(!p.is_empty(), proposed, "prefer written: {prefer_written}");
            if proposed {
                // Fake scores tie, so the span may take "de" along; real ones decide.
                assert!(p[0].old_text.ends_with("fluïde audio"), "{}", p[0].old_text);
                assert!(!p[0].same && p[0].checked);
            }
        }
    }

    #[test]
    fn edited_words_and_the_fixed_words_are_never_proposed() {
        let mut t = transcript(&["met fluid audio gewerkt.", "Fluid audio in de zaal."]);
        t.edit_words(4, 1, "Fluid");
        let before = t.segments[1].clone();
        let c = correction(
            t.clone(),
            &edit(1, 2, "FluidAudio", "fluid audio", "FluidAudio"),
            &pieces(),
            4.0,
        );
        assert!(c.proposals().is_empty());
        assert!(c.jobs().is_empty());
        let fixed = c.apply(&[]);
        assert_eq!(fixed.segments[1], before);
        assert_eq!(texts(&fixed)[0], "met FluidAudio gewerkt.");
    }

    #[test]
    fn punctuation_around_a_fix_is_not_looked_for() {
        let t = transcript(&["Hij, wils, loog.", "hij wils loog."]);
        let c = correction(t, &edit(1, 1, "Wales,", "wils,", "Wales,"), &pieces(), 4.0);
        let p = c.proposals();
        assert_eq!(p.len(), 1, "{p:?}");
        assert_eq!(
            (p[0].old_text.as_str(), p[0].new_text.as_str()),
            ("wils", "Wales")
        );
    }

    #[test]
    fn a_fix_of_hyphens_or_spaces_finds_the_same_words() {
        let t = transcript(&[
            "het King George eiland is koud.",
            "naar George eiland, varen.",
            "het George-eiland.",
        ]);
        let c = correction(
            t,
            &edit(2, 2, "George-eiland", "George eiland", "George-eiland"),
            &pieces(),
            4.0,
        );
        let p = c.proposals();
        assert_eq!(p.len(), 1, "{p:?}");
        assert_eq!(
            (p[0].old_text.as_str(), p[0].new_text.as_str()),
            ("George eiland,", "George-eiland,")
        );
        assert!(p[0].same && p[0].checked);
    }

    #[test]
    fn what_only_sounds_like_a_short_fix_is_not_checked() {
        let t = transcript(&["werd ontvangen door Won kon.", "het Corps kan zes inches."]);
        let mut c = correction(t, &edit(4, 1, "Kan.", "kon", "Kan"), &pieces(), 4.0);
        for job in c.jobs() {
            let scores: Vec<_> = job
                .candidates
                .iter()
                .map(|x| fake_scores(x, false))
                .collect();
            c.submit_scores(job.job_id, &scores);
        }
        let p = c.proposals();
        assert!(!p.is_empty());
        assert!(p.iter().all(|p| !p.same && !p.checked), "{p:?}");
    }

    #[test]
    fn a_fix_of_case_only_leaves_the_same_words_to_the_audio() {
        let t = transcript(&["in leiden gewoond.", "de mensen leiden het."]);
        let mut c = correction(t, &edit(1, 1, "Leiden", "leiden", "Leiden"), &pieces(), 4.0);
        assert_eq!(c.jobs().len(), 1);
        for job in c.jobs() {
            let scores: Vec<_> = job
                .candidates
                .iter()
                .map(|x| fake_scores(x, true))
                .collect();
            c.submit_scores(job.job_id, &scores);
        }
        assert!(c.proposals().is_empty(), "{:?}", c.proposals());
    }

    #[test]
    fn a_fix_of_case_only_of_an_ordinary_word_searches_nothing() {
        let t = transcript(&["het huis van ons."; 12]);
        let c = correction(t, &edit(2, 1, "Van", "van", "Van"), &pieces(), 4.0);
        assert!(c.jobs().is_empty() && c.proposals().is_empty());
    }

    #[test]
    fn the_same_words_at_many_places_are_not_checked() {
        let mut sentences = vec!["dat is het."; 12];
        sentences.push("en dat ook.");
        let t = transcript(&sentences);
        let c = correction(t, &edit(0, 1, "Dit", "dat", "dit"), &pieces(), 4.0);
        let p = c.proposals();
        assert_eq!(p.len(), 12);
        assert!(p.iter().all(|p| p.same && !p.checked));
    }

    #[test]
    fn a_punctuation_fix_searches_nothing() {
        let t = transcript(&["ja dat klopt", "ja dat klopt"]);
        let c = correction(t, &edit(2, 1, "klopt.", "klopt", "klopt."), &pieces(), 4.0);
        assert!(c.proposals().is_empty() && c.jobs().is_empty());
        assert_eq!(texts(&c.apply(&[]))[0], "ja dat klopt.");
    }

    #[test]
    fn an_english_fix_finds_english_sound_alikes() {
        // "Lea" sounds like "Leigh" and "Lee" in English; the Dutch key keeps them apart.
        let t = transcript(&["we met Lee today.", "then Lea went home."]);
        let fix = edit(2, 1, "Leigh", "Lee", "Leigh");
        let dutch = correction(t.clone(), &fix, &pieces(), 4.0);
        assert!(dutch.jobs().is_empty() && dutch.proposals().is_empty());
        let mut c = Correction::new(t, &fix, &pieces(), 4.0, SpokenLanguage::En);
        let jobs = c.jobs();
        assert_eq!(jobs.len(), 1);
        assert_eq!(jobs[0].segment_id, 1);
        for job in &jobs {
            let scores: Vec<_> = job
                .candidates
                .iter()
                .map(|x| fake_scores(x, false))
                .collect();
            c.submit_scores(job.job_id, &scores);
        }
        let p = c.proposals();
        assert_eq!(p.len(), 1, "{p:?}");
        assert_eq!(
            (p[0].old_text.as_str(), p[0].new_text.as_str()),
            ("Lea", "Leigh")
        );
        assert!(!p[0].same && p[0].checked);
    }
}
