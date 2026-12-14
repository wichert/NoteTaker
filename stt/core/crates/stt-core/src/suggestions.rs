//! Suggestions after a recording (ADR 0007): words the transcript probably got wrong, for a
//! person to take over or ignore.
//!
//! Two sources:
//! - **The language model.** The transcript is cut into blocks of whole sentences; for each,
//!   the core asks the host to run its language model ([`LlmJob`], answered with JSON in the
//!   schema [`LLM_SCHEMA`] describes). The model's proposals are validated hard: the words must
//!   be in the block, the change must be one of words (not case or punctuation), short, and
//!   clear of edited words.
//! - **Name spelling.** A name written two ways in one transcript ("Kees", "Cees") is written
//!   the way the word list, a person, or most of the transcript writes it.
//!
//! Every proposal that passes is checked against the audio with the M4 scoring round trip
//! ([`ScoreJob`]): it is kept unless the audio clearly favors what was written
//! ([`MIN_GAIN`]). Kept suggestions are stored in the transcript
//! ([`Transcript::suggestions`]) until they are taken over or dismissed.

use crate::corrections::{changes_words, positions, spelling, tokenize};
use crate::vocabulary::{self, HypWord, Pieces, ScoreCandidate, SequenceScores, Term};
use crate::{ScoreJob, Token, Transcript, Word, SAMPLE_RATE};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ops::Range;

/// Words per block given to the language model (its context is 4,096 tokens).
pub const BLOCK_WORDS: usize = 350;
/// A block that is still too long at this size is skipped.
const MIN_BLOCK_WORDS: usize = 40;
/// A proposal replaces at most this many words…
const MAX_OLD_WORDS: usize = 4;
/// …with at most this many.
const MAX_NEW_WORDS: usize = 6;
/// Words the model proposes to change may occur at most this often in their block.
const MAX_MATCHES: usize = 2;
/// The word-list terms given to the model, at most.
const MAX_TERMS: usize = 60;
/// Names shorter than this are left alone: they sound like too many other words.
const MIN_NAME_LETTERS: usize = 4;
/// A proposal is kept unless the audio favors what was written by more than this (natural
/// log). The speech model is sure of what it wrote, so even right fixes score well below it
/// (−10 to −40 on FLEURS-nl); this only rejects new words the audio clearly does not have.
/// Tuned with `eval/suggest.py`.
pub const MIN_GAIN: f32 = -45.0;
/// The words the model changes must sound like the new ones at least this much
/// ([`vocabulary::similarity`]): a misheard word sounds like what was said, a rewrite does not
/// ("creditcard" → "cash"). Tuned with `eval/suggest.py`.
pub const MIN_SOUND: f32 = 0.6;
/// Words of context on each side of a suggestion.
const CONTEXT_WORDS: usize = 4;

/// The JSON the language model answers with: `{"fixes": [{"old": "…", "new": "…"}]}`. Hosts
/// with guided generation build this shape; `old` is words as they are in the text, `new` what
/// was said.
pub const LLM_SCHEMA: &str = r#"{"type":"object","properties":{"fixes":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"old":{"type":"string"},"new":{"type":"string"}},"required":["old","new"]}}},"required":["fixes"]}"#;

const INSTRUCTIONS: &str = "Je controleert een Nederlandse tekst die door spraakherkenning is \
uitgeschreven. Spraakherkenning hoort soms een woord verkeerd: er staat dan een woord dat \
ongeveer zo klinkt als wat er gezegd is, maar dat niet in de zin past, of een naam die verkeerd \
gespeld is. Zoek alleen zulke fouten. Verander niets wat klopt: geen stijl, geen zinsbouw, \
geen leestekens, geen hoofdletters. Neem bij elke verbetering de woorden letterlijk over zoals \
ze in de tekst staan (één tot vier woorden), en geef wat er gezegd moet zijn. Geef niets als \
alles klopt.";

/// Where a suggestion comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum SuggestionKind {
    /// The language model.
    Model,
    /// A name written another way in the rest of the transcript.
    Spelling,
}

/// A suggestion as stored in the transcript: found again by the time its words start and
/// their text, so edits elsewhere do not move it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct StoredSuggestion {
    pub id: u32,
    pub start: f64,
    pub old_text: String,
    pub new_text: String,
    pub kind: SuggestionKind,
}

/// A suggestion a person ignored: not made again.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct DismissedSuggestion {
    pub old_text: String,
    pub new_text: String,
}

/// A suggestion where it is now: words `first..first + count` (see the addressing notes in
/// [`crate::corrections`]) would become `new_text`.
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Suggestion {
    pub id: u32,
    pub first: u32,
    pub count: u32,
    pub old_text: String,
    pub new_text: String,
    pub start: f64,
    pub end: f64,
    /// Words just before and after, for showing it in context.
    pub before: String,
    pub after: String,
    pub kind: SuggestionKind,
}

/// Work item: run the language model with these instructions on `prompt`, and answer with
/// [`SuggestionSearch::submit_llm`].
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct LlmJob {
    pub job_id: u64,
    pub instructions: String,
    pub prompt: String,
}

/// The host's answer to an [`LlmJob`].
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum LlmAnswer {
    /// JSON in the shape of [`LLM_SCHEMA`].
    Json { json: String },
    /// The block did not fit the model's context: it is asked again in two halves.
    TooLong,
    /// No answer (the model refused or failed): the block is skipped.
    Failed,
}

/// What became of a proposal, for evaluation.
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SuggestionVerdict {
    pub kind: SuggestionKind,
    pub old_text: String,
    pub new_text: String,
    /// Where, if it was found in the text.
    pub first: Option<u32>,
    pub count: u32,
    /// How much better the new words scored than what was written, if scored.
    pub gain: Option<f32>,
    /// "kept", or why not.
    pub verdict: String,
}

#[derive(Deserialize)]
struct LlmFixes {
    #[serde(default)]
    fixes: Vec<LlmFix>,
}

#[derive(Deserialize)]
struct LlmFix {
    #[serde(default)]
    old: String,
    #[serde(default)]
    new: String,
}

struct Found {
    first: usize,
    count: usize,
    new_text: String,
    kind: SuggestionKind,
    segment: usize,
    candidate: ScoreCandidate,
    gain: Option<f32>,
    verdict: usize,
}

/// How alike the words that differ sound ("de ziekte" → "de pest": "ziekte" and "pest"). Words
/// that differ only in punctuation or spaces sound the same.
fn sound_alike(old: &str, new: &str) -> f32 {
    let a: Vec<&str> = old.split_whitespace().collect();
    let b: Vec<&str> = new.split_whitespace().collect();
    let same = |x: &&str, y: &&str| norm(x) == norm(y);
    let lead = a.iter().zip(&b).take_while(|(x, y)| same(x, y)).count();
    let trail = a[lead..]
        .iter()
        .rev()
        .zip(b[lead..].iter().rev())
        .take_while(|(x, y)| same(x, y))
        .count();
    let a = a[lead..a.len() - trail].join(" ");
    let b = b[lead..b.len() - trail].join(" ");
    if vocabulary::sound(&a) == vocabulary::sound(&b) {
        return 1.0;
    }
    vocabulary::similarity(&a, &b)
}

fn bare(s: &str) -> &str {
    s.trim_matches(|c: char| !c.is_alphanumeric())
}

fn norm(s: &str) -> String {
    bare(s).to_lowercase()
}

/// Looks for suggestions in a transcript (see the module notes). Ask [`Self::llm_jobs`] until
/// there are none, then answer [`Self::score_jobs`], then take [`Self::result`].
pub struct SuggestionSearch {
    transcript: Transcript,
    words: Vec<Word>,
    /// Per word: its segment, and whether it starts a sentence.
    segment_of: Vec<usize>,
    starts_sentence: Vec<bool>,
    /// Per segment: its first word.
    segment_start: Vec<usize>,
    pieces: Pieces,
    terms: Vec<Term>,
    blocks: HashMap<u64, Range<usize>>,
    pending: Vec<u64>,
    next_block: u64,
    tokenized: HashMap<usize, (Vec<HypWord>, Vec<Token>)>,
    found: Vec<Found>,
    verdicts: Vec<SuggestionVerdict>,
    jobs: Option<Vec<ScoreJob>>,
    scoring: HashMap<u64, Vec<usize>>,
}

impl SuggestionSearch {
    /// `terms` are the recording's word lists; `pieces` the speech model's tokens.
    pub fn new(transcript: Transcript, terms: Vec<Term>, pieces: Pieces) -> Self {
        let at = positions(&transcript);
        let words = transcript.words();
        let segment_of = at.iter().map(|p| p.0).collect();
        let starts_sentence = at.iter().map(|p| p.2 == 0).collect();
        let mut segment_start = Vec::with_capacity(transcript.segments.len());
        let mut n = 0;
        for seg in &transcript.segments {
            segment_start.push(n);
            n += seg.sentences.iter().map(|s| s.words.len()).sum::<usize>();
        }
        let mut s = SuggestionSearch {
            transcript,
            words,
            segment_of,
            starts_sentence,
            segment_start,
            pieces,
            terms,
            blocks: HashMap::new(),
            pending: Vec::new(),
            next_block: 0,
            tokenized: HashMap::new(),
            found: Vec::new(),
            verdicts: Vec::new(),
            jobs: None,
            scoring: HashMap::new(),
        };
        // Blocks of whole sentences.
        let mut from = 0;
        for i in 0..s.words.len() {
            let ends = i + 1 == s.words.len() || s.starts_sentence[i + 1];
            if ends && i + 1 - from >= BLOCK_WORDS {
                s.add_block(from..i + 1);
                from = i + 1;
            }
        }
        if from < s.words.len() {
            s.add_block(from..s.words.len());
        }
        s.spelling();
        s
    }

    fn add_block(&mut self, words: Range<usize>) {
        let id = self.next_block;
        self.next_block += 1;
        self.blocks.insert(id, words);
        self.pending.push(id);
    }

    /// The blocks still to be run by the language model.
    pub fn llm_jobs(&self) -> Vec<LlmJob> {
        let mut terms: Vec<&str> = self.terms.iter().map(|t| t.text.as_str()).collect();
        terms.truncate(MAX_TERMS);
        let known = if terms.is_empty() {
            String::new()
        } else {
            format!(
                "Woorden en namen die in deze opname voorkomen: {}.\n\n",
                terms.join(", ")
            )
        };
        self.pending
            .iter()
            .map(|&id| {
                let text = self.words[self.blocks[&id].clone()]
                    .iter()
                    .map(|w| w.text.as_str())
                    .collect::<Vec<_>>()
                    .join(" ");
                LlmJob {
                    job_id: id,
                    instructions: INSTRUCTIONS.to_string(),
                    prompt: format!("{known}Tekst:\n{text}"),
                }
            })
            .collect()
    }

    /// The language model's answer to a block.
    pub fn submit_llm(&mut self, job_id: u64, answer: LlmAnswer) {
        let Some(i) = self.pending.iter().position(|&id| id == job_id) else {
            return;
        };
        self.pending.remove(i);
        let block = self.blocks[&job_id].clone();
        match answer {
            LlmAnswer::Failed => {}
            LlmAnswer::TooLong => {
                if block.len() >= 2 * MIN_BLOCK_WORDS {
                    let mid = block.start + block.len() / 2;
                    // At a sentence start near the middle, if there is one.
                    let cut = (mid..block.end)
                        .chain((block.start + 1..mid).rev())
                        .find(|&w| self.starts_sentence[w])
                        .unwrap_or(mid);
                    self.add_block(block.start..cut);
                    self.add_block(cut..block.end);
                }
            }
            LlmAnswer::Json { json } => {
                let Ok(answer) = serde_json::from_str::<LlmFixes>(&json) else {
                    return;
                };
                for fix in answer.fixes {
                    self.model_fix(&block, fix.old.trim(), fix.new.trim());
                }
            }
        }
    }

    fn verdict(
        &mut self,
        kind: SuggestionKind,
        old: &str,
        new: &str,
        at: Option<Range<usize>>,
        why: &str,
    ) -> usize {
        self.verdicts.push(SuggestionVerdict {
            kind,
            old_text: old.to_string(),
            new_text: new.to_string(),
            first: at.as_ref().map(|r| r.start as u32),
            count: at.map(|r| r.len() as u32).unwrap_or(0),
            gain: None,
            verdict: why.to_string(),
        });
        self.verdicts.len() - 1
    }

    fn model_fix(&mut self, block: &Range<usize>, old: &str, new: &str) {
        let kind = SuggestionKind::Model;
        let old_words: Vec<String> = old
            .split_whitespace()
            .map(norm)
            .filter(|w| !w.is_empty())
            .collect();
        let new_count = new.split_whitespace().count();
        if old_words.is_empty() || new_count == 0 {
            self.verdict(kind, old, new, None, "empty");
            return;
        }
        if old_words.len() > MAX_OLD_WORDS || new_count > MAX_NEW_WORDS {
            self.verdict(kind, old, new, None, "too many words");
            return;
        }
        if !changes_words(old, new) {
            self.verdict(kind, old, new, None, "no change");
            return;
        }
        if spelling(old).to_lowercase() == spelling(new).to_lowercase() {
            self.verdict(kind, old, new, None, "case only");
            return;
        }
        // Numbers are not something to guess.
        let digits = |s: &str| -> Vec<String> {
            s.split(|c: char| !c.is_ascii_digit())
                .filter(|d| !d.is_empty())
                .map(String::from)
                .collect()
        };
        if digits(old) != digits(new) {
            self.verdict(kind, old, new, None, "changes a number");
            return;
        }
        if sound_alike(old, new) < MIN_SOUND {
            self.verdict(kind, old, new, None, "does not sound alike");
            return;
        }
        let n = old_words.len();
        let matches: Vec<usize> = (block.start..block.end.saturating_sub(n - 1))
            .filter(|&i| (0..n).all(|k| norm(&self.words[i + k].text) == old_words[k]))
            .collect();
        if matches.is_empty() {
            self.verdict(kind, old, new, None, "not in the text");
            return;
        }
        if matches.len() > MAX_MATCHES {
            self.verdict(kind, old, new, None, "too common");
            return;
        }
        for i in matches {
            self.propose(i..i + n, new, kind);
        }
    }

    /// Names written two ways (see the module notes).
    fn spelling(&mut self) {
        let kind = SuggestionKind::Spelling;
        // Capitalized words that look like names (not all capitals), by spelling.
        let mut spellings: Vec<String> = Vec::new();
        let mut places: Vec<Vec<usize>> = Vec::new();
        let mut inside: Vec<bool> = Vec::new();
        for (i, w) in self.words.iter().enumerate() {
            let core = bare(&w.text);
            let mut chars = core.chars();
            let upper = chars.next().is_some_and(char::is_uppercase);
            if !upper
                || core.chars().filter(|c| c.is_alphabetic()).count() < MIN_NAME_LETTERS
                || !core.chars().any(char::is_lowercase)
                || core.contains(char::is_whitespace)
            {
                continue;
            }
            let k = match spellings.iter().position(|s| s == core) {
                Some(k) => k,
                None => {
                    spellings.push(core.to_string());
                    places.push(Vec::new());
                    inside.push(false);
                    spellings.len() - 1
                }
            };
            places[k].push(i);
            inside[k] |= !self.starts_sentence[i];
        }
        // Spellings that sound alike, grouped (a "c" may also sound like "k" in a name).
        let keys = |s: &str| {
            let k1 = vocabulary::sound(s);
            let k2 = vocabulary::sound(&s.to_lowercase().replace('c', "k"));
            [k1, k2]
        };
        let n = spellings.len();
        let mut group: Vec<usize> = (0..n).collect();
        fn root(g: &mut [usize], mut i: usize) -> usize {
            while g[i] != i {
                g[i] = g[g[i]];
                i = g[i];
            }
            i
        }
        let all_keys: Vec<[String; 2]> = spellings.iter().map(|s| keys(s)).collect();
        let mut by_key: HashMap<&str, usize> = HashMap::new();
        for (k, ks) in all_keys.iter().enumerate() {
            for key in ks {
                if let Some(&other) = by_key.get(key.as_str()) {
                    let (a, b) = (root(&mut group, k), root(&mut group, other));
                    group[a] = b;
                } else {
                    by_key.insert(key.as_str(), k);
                }
            }
        }
        let mut groups: HashMap<usize, Vec<usize>> = HashMap::new();
        for k in 0..n {
            let r = root(&mut group, k);
            groups.entry(r).or_default().push(k);
        }
        let mut proposals: Vec<(usize, String)> = Vec::new();
        for members in groups.values() {
            // Two spellings at least, not only in case, and a name inside a sentence.
            let mut distinct: Vec<String> = members
                .iter()
                .map(|&k| spellings[k].to_lowercase())
                .collect();
            distinct.sort();
            distinct.dedup();
            if distinct.len() < 2 || !members.iter().any(|&k| inside[k]) {
                continue;
            }
            let from_list = self.terms.iter().map(|t| t.text.as_str()).find(|t| {
                !t.contains(char::is_whitespace) && members.iter().any(|&k| all_keys[k] == keys(t))
            });
            let edited: Vec<usize> = members
                .iter()
                .copied()
                .filter(|&k| places[k].iter().any(|&i| self.words[i].edited))
                .collect();
            let winner = if let Some(t) = from_list {
                t.to_string()
            } else if edited.len() == 1 {
                spellings[edited[0]].clone()
            } else if edited.len() > 1 {
                continue;
            } else {
                let mut counts: Vec<(usize, usize)> =
                    members.iter().map(|&k| (places[k].len(), k)).collect();
                counts.sort_by(|a, b| b.cmp(a));
                if counts[0].0 < 2 || counts[0].0 < 2 * counts[1].0 {
                    continue;
                }
                spellings[counts[0].1].clone()
            };
            for &k in members {
                if spellings[k] == winner {
                    continue;
                }
                for &i in &places[k] {
                    proposals.push((i, winner.clone()));
                }
            }
        }
        proposals.sort();
        for (i, winner) in proposals {
            let old = self.words[i].text.clone();
            if self.words[i].edited {
                self.verdict(kind, &old, &winner, Some(i..i + 1), "edited words");
                continue;
            }
            self.propose(i..i + 1, &winner, kind);
        }
    }

    /// The tokens of segment `g`'s words, made once.
    fn segment_tokens(&mut self, g: usize) -> &(Vec<HypWord>, Vec<Token>) {
        if !self.tokenized.contains_key(&g) {
            let words: Vec<Word> = self.transcript.segments[g]
                .sentences
                .iter()
                .flat_map(|s| s.words.iter().cloned())
                .collect();
            let t = tokenize(&words, &self.pieces);
            self.tokenized.insert(g, t);
        }
        &self.tokenized[&g]
    }

    /// Words `range` (all of them) might be `new`: checks it and asks for its scores.
    fn propose(&mut self, range: Range<usize>, new: &str, kind: SuggestionKind) {
        let old = self.words[range.clone()]
            .iter()
            .map(|w| w.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let g = self.segment_of[range.start];
        if self.segment_of[range.end - 1] != g {
            self.verdict(kind, &old, new, Some(range), "across utterances");
            return;
        }
        if self.words[range.clone()].iter().any(|w| w.edited) {
            self.verdict(kind, &old, new, Some(range), "edited words");
            return;
        }
        if self
            .found
            .iter()
            .any(|f| f.first < range.end && range.start < f.first + f.count)
        {
            self.verdict(kind, &old, new, Some(range), "overlaps another");
            return;
        }
        let local = range.start - self.segment_start[g]..range.end - self.segment_start[g];
        let end_sample =
            (self.transcript.segments[g].end.max(0.0) * SAMPLE_RATE as f64).round() as u64;
        let pieces = std::mem::take(&mut self.pieces);
        let (hyp, tokens) = self.segment_tokens(g).clone();
        let core = bare(new).to_string();
        let mut copy = hyp.clone();
        vocabulary::replace(&mut copy, local.clone(), &core);
        let added = copy.len() + local.len() - hyp.len();
        let new_text = copy[local.start..local.start + added]
            .iter()
            .map(|w| w.word.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let text = vocabulary::written(&core, &hyp, local.start);
        let candidate = vocabulary::candidate(&[text], &pieces, &hyp, local, &tokens, end_sample);
        self.pieces = pieces;
        if self
            .transcript
            .dismissed
            .iter()
            .any(|d| d.old_text == old && d.new_text == new_text)
        {
            self.verdict(kind, &old, &new_text, Some(range), "dismissed before");
            return;
        }
        let Some(candidate) = candidate else {
            self.verdict(kind, &old, &new_text, Some(range), "cannot be checked");
            return;
        };
        let verdict = self.verdict(kind, &old, &new_text, Some(range.clone()), "not scored");
        self.found.push(Found {
            first: range.start,
            count: range.len(),
            new_text,
            kind,
            segment: g,
            candidate,
            gain: None,
            verdict,
        });
    }

    /// What the host has to score, once every block is answered: one job per segment with
    /// suggestions. Empty while blocks are still pending.
    pub fn score_jobs(&mut self) -> Vec<ScoreJob> {
        if !self.pending.is_empty() {
            return Vec::new();
        }
        if let Some(jobs) = &self.jobs {
            return jobs.clone();
        }
        let mut by_segment: Vec<(usize, Vec<usize>)> = Vec::new();
        for (i, f) in self.found.iter().enumerate() {
            match by_segment.iter_mut().find(|(g, _)| *g == f.segment) {
                Some((_, items)) => items.push(i),
                None => by_segment.push((f.segment, vec![i])),
            }
        }
        let mut jobs = Vec::new();
        for (g, items) in by_segment {
            let seg = &self.transcript.segments[g];
            let end_sample = (seg.end.max(0.0) * SAMPLE_RATE as f64).round() as u64;
            let candidates: Vec<ScoreCandidate> = items
                .iter()
                .map(|&i| self.found[i].candidate.clone())
                .collect();
            let job_id = jobs.len() as u64;
            jobs.push(ScoreJob {
                job_id,
                segment_id: seg.id,
                audio: vocabulary::job_audio(&candidates, end_sample),
                candidates,
            });
            self.scoring.insert(job_id, items);
        }
        self.jobs = Some(jobs.clone());
        jobs
    }

    /// The host's scores for a job, as for [`crate::Core::submit_scores`].
    pub fn submit_scores(&mut self, job_id: u64, scores: &[Vec<SequenceScores>]) {
        let Some(items) = self.scoring.get(&job_id).cloned() else {
            return;
        };
        for (i, answer) in items.into_iter().zip(scores) {
            let gain = vocabulary::gain(&self.found[i].candidate, answer);
            self.found[i].gain = gain;
            let v = self.found[i].verdict;
            self.verdicts[v].gain = gain;
            self.verdicts[v].verdict = match gain {
                Some(g) if g > MIN_GAIN => "kept",
                Some(_) => "audio disagrees",
                // The host skips words the model finds implausible there (ParakeetScorer).
                None => "implausible",
            }
            .to_string();
        }
    }

    /// Every proposal and what became of it, in the order they were made.
    pub fn verdicts(&self) -> Vec<SuggestionVerdict> {
        self.verdicts.clone()
    }

    /// The transcript with this search's suggestions, replacing any earlier ones.
    pub fn result(&self) -> Transcript {
        let mut t = self.transcript.clone();
        let mut kept: Vec<&Found> = self
            .found
            .iter()
            .filter(|f| f.gain.is_some_and(|g| g > MIN_GAIN))
            .collect();
        kept.sort_by_key(|f| f.first);
        t.suggestions = kept
            .iter()
            .enumerate()
            .map(|(n, f)| StoredSuggestion {
                id: n as u32 + 1,
                start: self.words[f.first].start,
                old_text: text(&self.words[f.first..f.first + f.count]),
                new_text: f.new_text.clone(),
                kind: f.kind,
            })
            .collect();
        t
    }
}

fn text(words: &[Word]) -> String {
    words
        .iter()
        .map(|w| w.text.as_str())
        .collect::<Vec<_>>()
        .join(" ")
}

impl Transcript {
    /// Where a stored suggestion's words are now, if they are still there and not edited.
    fn locate(&self, words: &[Word], s: &StoredSuggestion) -> Option<Range<usize>> {
        let n = s.old_text.split_whitespace().count();
        let i = words
            .iter()
            .position(|w| (w.start - s.start).abs() < 0.005)?;
        let range = i..i + n;
        (range.end <= words.len()
            && text(&words[range.clone()]) == s.old_text
            && !words[range.clone()].iter().any(|w| w.edited))
        .then_some(range)
    }

    /// The suggestions that still apply, in time order.
    pub fn suggestions(&self) -> Vec<Suggestion> {
        let words = self.words();
        self.suggestions
            .iter()
            .filter_map(|s| {
                let r = self.locate(&words, s)?;
                Some(Suggestion {
                    id: s.id,
                    first: r.start as u32,
                    count: r.len() as u32,
                    old_text: s.old_text.clone(),
                    new_text: s.new_text.clone(),
                    start: words[r.start].start,
                    end: words[r.end - 1].end,
                    before: text(&words[r.start.saturating_sub(CONTEXT_WORDS)..r.start]),
                    after: text(&words[r.end..(r.end + CONTEXT_WORDS).min(words.len())]),
                    kind: s.kind,
                })
            })
            .collect()
    }

    /// Writes suggestion `id` (its words are then edited) and forgets it, with any that no
    /// longer apply. False if it does not apply.
    pub fn accept_suggestion(&mut self, id: u32) -> bool {
        let Some(s) = self.suggestions().into_iter().find(|s| s.id == id) else {
            return false;
        };
        self.edit_words(s.first as usize, s.count as usize, &s.new_text);
        self.suggestions.retain(|x| x.id != id);
        self.prune_suggestions();
        true
    }

    /// Forgets suggestion `id`, and does not make it again.
    pub fn dismiss_suggestion(&mut self, id: u32) -> bool {
        let Some(i) = self.suggestions.iter().position(|s| s.id == id) else {
            return false;
        };
        let s = self.suggestions.remove(i);
        self.dismissed.push(DismissedSuggestion {
            old_text: s.old_text,
            new_text: s.new_text,
        });
        self.prune_suggestions();
        true
    }

    /// Forgets the suggestions that no longer apply (their words changed or were edited).
    pub(crate) fn prune_suggestions(&mut self) {
        let words = self.words();
        let keep: Vec<bool> = self
            .suggestions
            .iter()
            .map(|s| self.locate(&words, s).is_some())
            .collect();
        let mut k = keep.into_iter();
        self.suggestions.retain(|_| k.next().unwrap_or(false));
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

    /// Runs a search with the model answering `answers` per block in turn, and the audio
    /// favoring the new words unless `prefer_written`.
    fn run(s: &mut SuggestionSearch, answers: &[&str], prefer_written: bool) {
        let mut answers = answers.iter();
        while let Some(job) = s.llm_jobs().first().cloned() {
            let json = answers
                .next()
                .map(|a| a.to_string())
                .unwrap_or_else(|| r#"{"fixes":[]}"#.into());
            s.submit_llm(job.job_id, LlmAnswer::Json { json });
        }
        for job in s.score_jobs() {
            let scores: Vec<_> = job
                .candidates
                .iter()
                .map(|c| fake_scores(c, prefer_written))
                .collect();
            s.submit_scores(job.job_id, &scores);
        }
    }

    fn verdict(s: &SuggestionSearch, old: &str) -> String {
        s.verdicts()
            .iter()
            .find(|v| v.old_text.trim_end_matches(['.', ',']) == old)
            .map(|v| v.verdict.clone())
            .unwrap_or_else(|| "none".into())
    }

    #[test]
    fn the_model_is_asked_per_block_with_the_word_list() {
        let t = transcript(&["de deadline van maar.", "dat klopt."]);
        let terms = vec![Term {
            text: "FluidAudio".into(),
            alternatives: vec![],
        }];
        let s = SuggestionSearch::new(t, terms, pieces());
        let jobs = s.llm_jobs();
        assert_eq!(jobs.len(), 1);
        assert!(jobs[0].prompt.contains("FluidAudio"));
        assert!(jobs[0].prompt.ends_with("de deadline van maar. dat klopt."));
    }

    #[test]
    fn a_model_fix_the_audio_agrees_with_is_kept() {
        let t = transcript(&["de deadline van maar.", "dat klopt."]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"van maar","new":"van maart"}]}"#],
            false,
        );
        assert_eq!(verdict(&s, "van maar"), "kept");
        let t = s.result();
        let found = t.suggestions();
        assert_eq!(found.len(), 1);
        assert_eq!(
            (found[0].old_text.as_str(), found[0].new_text.as_str()),
            ("van maar.", "van maart.")
        );
        assert_eq!(found[0].before, "de deadline");
        assert_eq!(found[0].kind, SuggestionKind::Model);
    }

    #[test]
    fn a_model_fix_the_audio_disagrees_with_is_dropped() {
        let t = transcript(&["de deadline van maar."]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"maar","new":"maart"}]}"#],
            true,
        );
        assert_eq!(verdict(&s, "maar"), "audio disagrees");
        assert!(s.result().suggestions.is_empty());
    }

    #[test]
    fn invalid_model_fixes_are_rejected() {
        let t = transcript(&[
            "het huis is groot.",
            "het is de het is de het is de.",
            "hij ging naar huis.",
            "er waren 53 mensen.",
        ]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        let answer = r#"{"fixes":[
            {"old":"van maar","new":"van maart"},
            {"old":"huis","new":"huis"},
            {"old":"groot","new":"Groot"},
            {"old":"het is","new":"het iss"},
            {"old":"hij ging naar huis","new":"zij ging toen weer naar haar oude huis"},
            {"old":"het huis is groot hier","new":"x"},
            {"old":"","new":"x"},
            {"old":"waren 53","new":"waren 54"},
            {"old":"het huis","new":"de woning"}
        ]}"#;
        run(&mut s, &[answer], false);
        let v: Vec<(String, String)> = s
            .verdicts()
            .into_iter()
            .map(|v| (v.old_text, v.verdict))
            .collect();
        let why = |old: &str| v.iter().find(|x| x.0 == old).map(|x| x.1.clone()).unwrap();
        assert_eq!(why("van maar"), "not in the text");
        assert_eq!(why("huis"), "no change");
        assert_eq!(why("groot"), "case only");
        assert_eq!(why("het is"), "too common");
        assert_eq!(why("hij ging naar huis"), "too many words");
        assert_eq!(why("het huis is groot hier"), "too many words");
        assert_eq!(why(""), "empty");
        assert_eq!(why("waren 53"), "changes a number");
        assert_eq!(why("het huis"), "does not sound alike");
        assert!(s.result().suggestions.is_empty());
    }

    #[test]
    fn broken_json_and_refusals_suggest_nothing() {
        let t = transcript(&["de deadline van maar."]);
        let mut s = SuggestionSearch::new(t.clone(), vec![], pieces());
        run(&mut s, &["{not json"], false);
        assert!(s.result().suggestions.is_empty());
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        let job = s.llm_jobs()[0].job_id;
        s.submit_llm(job, LlmAnswer::Failed);
        assert!(s.llm_jobs().is_empty() && s.score_jobs().is_empty());
    }

    #[test]
    fn a_block_too_long_is_asked_again_in_halves() {
        let sentences: Vec<String> = (0..20)
            .map(|i| format!("dit is zin nummer {i} van de opname."))
            .collect();
        let refs: Vec<&str> = sentences.iter().map(|s| s.as_str()).collect();
        let t = transcript(&refs);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        let job = s.llm_jobs()[0].clone();
        s.submit_llm(job.job_id, LlmAnswer::TooLong);
        let halves = s.llm_jobs();
        assert_eq!(halves.len(), 2);
        // Split at a sentence.
        assert!(halves[0].prompt.ends_with("opname."));
        assert!(halves[1].prompt.contains("Tekst:\ndit is zin"));
    }

    #[test]
    fn edited_words_are_never_suggested() {
        let mut t = transcript(&["de deadline van maar.", "dat klopt."]);
        t.edit_words(3, 1, "maar.");
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"maar","new":"maart"}]}"#],
            false,
        );
        assert_eq!(verdict(&s, "maar"), "edited words");
        assert!(s.result().suggestions.is_empty());
    }

    #[test]
    fn a_name_written_two_ways_follows_the_rest() {
        let t = transcript(&[
            "toen zei Kees dat hij kwam.",
            "maar Cees wist het niet.",
            "en Cees bleef thuis.",
            "dus Cees ging niet.",
        ]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(&mut s, &[], false);
        let found = s.result().suggestions();
        assert_eq!(found.len(), 1, "{:?}", s.verdicts());
        assert_eq!(
            (found[0].old_text.as_str(), found[0].new_text.as_str()),
            ("Kees", "Cees")
        );
        assert_eq!(found[0].kind, SuggestionKind::Spelling);
    }

    #[test]
    fn the_word_list_or_a_persons_spelling_wins() {
        let sentences = [
            "toen zei Kees dat hij kwam.",
            "maar Cees wist het niet.",
            "en Cees bleef thuis.",
        ];
        let terms = vec![Term {
            text: "Kees".into(),
            alternatives: vec![],
        }];
        let mut s = SuggestionSearch::new(transcript(&sentences), terms, pieces());
        run(&mut s, &[], false);
        let found = s.result().suggestions();
        let new: Vec<&str> = found.iter().map(|f| f.new_text.as_str()).collect();
        assert_eq!(new, ["Kees", "Kees"]);

        let mut t = transcript(&sentences);
        t.edit_words(2, 1, "Kees");
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(&mut s, &[], false);
        assert_eq!(s.result().suggestions().len(), 2);
    }

    #[test]
    fn names_without_a_clear_majority_are_left_alone() {
        let t = transcript(&["toen zei Kees dat hij kwam.", "maar Cees wist het niet."]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(&mut s, &[], false);
        assert!(s.result().suggestions.is_empty());
    }

    #[test]
    fn suggestions_are_stored_taken_over_and_dismissed() {
        let t = transcript(&["de deadline van maar.", "het huis is grood.", "dat klopt."]);
        let mut s = SuggestionSearch::new(t.clone(), vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"van maar","new":"van maart"},{"old":"grood","new":"groot"}]}"#],
            false,
        );
        let mut t = s.result();
        // Stored, and read back from JSON.
        let mut t2 = Transcript::from_json(&t.to_json()).unwrap();
        assert_eq!(t2.suggestions().len(), 2);
        // An edit that adds words before a suggestion does not lose it.
        t2.edit_words(0, 1, "kijk, de");
        let s2 = t2.suggestions();
        assert_eq!(s2.len(), 2);
        assert_eq!(s2[0].first, 3);

        let ids: Vec<u32> = t.suggestions().iter().map(|s| s.id).collect();
        assert!(t.accept_suggestion(ids[0]));
        assert_eq!(t.words()[2].text, "van");
        assert_eq!(t.words()[3].text, "maart.");
        assert!(t.words()[3].edited);
        assert_eq!(t.suggestions().len(), 1);
        assert!(t.dismiss_suggestion(ids[1]));
        assert!(t.suggestions().is_empty());
        assert_eq!(t.dismissed.len(), 1);
        assert!(!t.accept_suggestion(ids[1]));

        // A dismissed suggestion is not made again.
        let mut s = SuggestionSearch::new(t.clone(), vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"grood","new":"groot"}]}"#],
            false,
        );
        assert_eq!(verdict(&s, "grood"), "dismissed before");
        assert!(s.result().suggestions.is_empty());
    }

    #[test]
    fn a_persons_fix_resolves_the_suggestions_it_touches() {
        let t = transcript(&["de deadline van maar.", "het huis is grood.", "dat klopt."]);
        let mut s = SuggestionSearch::new(t, vec![], pieces());
        run(
            &mut s,
            &[r#"{"fixes":[{"old":"van maar","new":"van maart"},{"old":"grood","new":"groot"}]}"#],
            false,
        );
        let mut t = s.result();
        assert_eq!(t.suggestions().len(), 2);
        // Only "maar." of "van maar.", written another way than suggested.
        t.edit_words(3, 1, "mei.");
        assert_eq!(t.suggestions().len(), 1);
        assert_eq!(t.suggestions()[0].old_text, "grood.");
        // Gone from the transcript too, not only hidden; nothing is dismissed.
        assert_eq!(t.suggestions.len(), 1);
        assert!(t.dismissed.is_empty());
        // A fix next to a suggestion leaves it.
        t.edit_words(6, 1, "erg");
        assert_eq!(t.suggestions.len(), 1);
        t.edit_words(7, 1, "groot.");
        assert!(t.suggestions.is_empty());
    }

    #[test]
    fn transcripts_without_suggestions_store_nothing_new() {
        let t = transcript(&["dat klopt."]);
        let json = t.to_json();
        assert!(!json.contains("suggestions") && !json.contains("dismissed"));
    }
}
