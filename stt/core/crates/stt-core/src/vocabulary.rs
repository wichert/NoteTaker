//! Word lists (M4, ADR 0003): writing the user's terms where they were spoken.
//!
//! For a final utterance the core looks for places where a term may have been misheard: words
//! that look or sound like it ([`find`]). If the words written there are the term in another
//! spelling, or exactly one of its alternatives, they are replaced at once. Otherwise the host
//! scores both the written words and the term over that stretch of audio with the ASR model
//! ([`ScoreCandidate`]), and the term replaces the words when its score comes close enough
//! ([`viterbi`], [`CoreConfig::vocabulary_boost`](crate::CoreConfig::vocabulary_boost)).

use crate::language::{english_sound, SpokenLanguage};
use crate::{Token, Word};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ops::Range;

/// A word-list entry: how to write it, and other ways it is written or said.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct Term {
    pub text: String,
    /// Other spellings or how it sounds ("fluid audio" for "FluidAudio"). Written words that are
    /// exactly one of these become `text`.
    #[serde(default)]
    pub alternatives: Vec<String>,
}

impl Term {
    /// Alternatives trimmed, empty ones dropped, sorted and deduplicated (ADR 0010: compared as a
    /// set).
    pub fn normalized(mut self) -> Term {
        let mut alternatives: Vec<String> = self
            .alternatives
            .iter()
            .map(|a| a.trim())
            .filter(|a| !a.is_empty())
            .map(String::from)
            .collect();
        alternatives.sort();
        alternatives.dedup();
        self.alternatives = alternatives;
        self
    }
}

/// A word-list term and the segments it applies to (ADR 0010): from `from_segment` (0: from the
/// start) up to, not including, `until_segment`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct VocabularyTerm {
    pub term: Term,
    pub from_segment: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[cfg_attr(feature = "uniffi", uniffi(default = None))]
    pub until_segment: Option<u64>,
}

/// Splits text into the model's token pieces the way its SentencePiece BPE tokenizer does:
/// per word (with a leading space), repeatedly merge the adjacent pair whose merged piece has
/// the lowest id. Reproduces the model's own split for 99.5% of multi-piece words on FLEURS-nl.
#[derive(Default)]
pub struct Pieces {
    ids: HashMap<String, u32>,
    texts: HashMap<u32, String>,
}

impl Pieces {
    /// `pieces[id]` is the text of token `id`; a leading space or '▁' starts a word. Special
    /// tokens (`<…>`) are never produced.
    pub fn new(pieces: &[String]) -> Self {
        let ids: HashMap<String, u32> = pieces
            .iter()
            .enumerate()
            .filter(|(_, p)| !p.is_empty() && !(p.starts_with('<') && p.ends_with('>')))
            .map(|(i, p)| (p.replace('▁', " "), i as u32))
            .collect();
        let texts = ids.iter().map(|(t, &i)| (i, t.clone())).collect();
        Pieces { ids, texts }
    }

    /// The text of token `id` (a leading space starts a word).
    pub fn text(&self, id: u32) -> Option<&str> {
        self.texts.get(&id).map(String::as_str)
    }

    pub fn is_empty(&self) -> bool {
        self.ids.is_empty()
    }

    /// The id of an engine token's text.
    pub fn id(&self, token: &str) -> Option<u32> {
        self.ids.get(&token.replace('▁', " ")).copied()
    }

    /// Token ids for `text`, or `None` if a character has no piece.
    pub fn encode(&self, text: &str) -> Option<Vec<u32>> {
        let mut out = Vec::new();
        for word in text.split_whitespace() {
            let mut parts: Vec<String> = std::iter::once(" ".to_string())
                .chain(word.chars().map(String::from))
                .collect();
            // A space on its own is not a piece in every vocabulary: start with " x" merged.
            if !self.ids.contains_key(" ") && parts.len() > 1 {
                let first = parts.remove(0) + &parts[0];
                parts[0] = first;
            }
            if parts.iter().any(|p| !self.ids.contains_key(p)) {
                return None;
            }
            loop {
                let best = (0..parts.len().saturating_sub(1))
                    .filter_map(|i| {
                        let merged = format!("{}{}", parts[i], parts[i + 1]);
                        self.ids.get(&merged).map(|&id| (id, i, merged))
                    })
                    .min_by_key(|(id, _, _)| *id);
                let Some((_, i, merged)) = best else { break };
                parts[i] = merged;
                parts.remove(i + 1);
            }
            out.extend(parts.iter().map(|p| self.ids[p]));
        }
        Some(out)
    }
}

/// A written word and the engine tokens it came from (indices into the ASR result's tokens).
#[derive(Clone, Debug)]
pub struct HypWord {
    pub word: Word,
    pub tokens: Range<usize>,
}

/// Work item part: score each token sequence over `[start_sample, end_sample)` of the
/// recording, after the tokens in `context`, and answer with one [`SequenceScores`] per
/// sequence. The first sequence is what was written there.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct ScoreCandidate {
    pub start_sample: u64,
    pub end_sample: u64,
    pub context: Vec<u32>,
    pub sequences: Vec<Vec<u32>>,
}

/// The model's log-probabilities for one sequence of n tokens over the candidate's frames:
/// for each frame and each prefix length k = 0…n (row-major, n + 1 values per frame), `emit`
/// is that of token k + 1 (unused for k = n) and `blank` that of moving to the next frame.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct SequenceScores {
    pub emit: Vec<f32>,
    pub blank: Vec<f32>,
}

/// The best alignment's log-probability: every token emitted in order (several may share a
/// frame), blank to move on from each frame (a transducer's Viterbi path).
pub fn viterbi(tokens: usize, scores: &SequenceScores) -> f32 {
    let width = tokens + 1;
    if scores.emit.len() != scores.blank.len() || !scores.emit.len().is_multiple_of(width) {
        return f32::NEG_INFINITY;
    }
    let mut dp = vec![f32::NEG_INFINITY; width];
    dp[0] = 0.0;
    for (emit, blank) in scores.emit.chunks(width).zip(scores.blank.chunks(width)) {
        for k in 0..tokens {
            dp[k + 1] = dp[k + 1].max(dp[k] + emit[k]);
        }
        for k in 0..width {
            dp[k] += blank[k];
        }
    }
    dp[tokens]
}

/// Lowercase letters and digits only.
fn plain(s: &str) -> String {
    s.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Lowercase letters and digits, with accents folded ("é" as "e").
pub(crate) fn folded(s: &str) -> String {
    plain(s)
        .chars()
        .map(|c| match c {
            'á' | 'à' | 'ä' | 'â' => 'a',
            'é' | 'è' | 'ë' | 'ê' => 'e',
            'í' | 'ì' | 'ï' | 'î' => 'i',
            'ó' | 'ò' | 'ö' | 'ô' => 'o',
            'ú' | 'ù' | 'ü' | 'û' => 'u',
            c => c,
        })
        .collect()
}

/// `s` with each run of the same letter written once.
pub(crate) fn undoubled(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if !out.ends_with(c) {
            out.push(c);
        }
    }
    out
}

/// A rough Dutch sound key: spellings that sound alike map to the same letters.
pub fn sound(s: &str) -> String {
    let mut s = folded(s);
    for (from, to) in [
        ("sch", "s"),
        ("ch", "g"),
        ("ij", "ei"),
        ("y", "i"),
        ("au", "ou"),
        ("ph", "f"),
        ("th", "t"),
        ("ce", "se"),
        ("ci", "si"),
        ("c", "k"),
        ("q", "k"),
        ("x", "ks"),
        ("z", "s"),
        ("v", "f"),
        ("w", "v"),
        ("dt", "t"),
        ("ie", "i"),
        ("oe", "u"),
    ] {
        s = s.replace(from, to);
    }
    if s.ends_with('d') {
        s.pop();
        s.push('t');
    }
    undoubled(&s)
}

/// The sound key for `language` ([`sound`] for Dutch, [`english_sound`] for English).
pub fn sound_in(s: &str, language: SpokenLanguage) -> String {
    match language {
        SpokenLanguage::Nl => sound(s),
        SpokenLanguage::En => english_sound(s),
    }
}

fn levenshtein(a: &[char], b: &[char]) -> usize {
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.iter().enumerate() {
        let mut prev = row[0];
        row[0] = i + 1;
        for (j, cb) in b.iter().enumerate() {
            let next = (row[j + 1] + 1)
                .min(row[j] + 1)
                .min(prev + (ca != cb) as usize);
            prev = row[j + 1];
            row[j + 1] = next;
        }
    }
    row[b.len()]
}

/// 1 for the same (Dutch) sound key, down to 0.
pub fn similarity(a: &str, b: &str) -> f32 {
    similarity_in(a, b, SpokenLanguage::Nl)
}

/// [`similarity`] with the sound key for `language`.
pub fn similarity_in(a: &str, b: &str, language: SpokenLanguage) -> f32 {
    let a: Vec<char> = sound_in(a, language).chars().collect();
    let b: Vec<char> = sound_in(b, language).chars().collect();
    key_similarity(&a, &b)
}

/// ``similarity`` of two sound keys.
fn key_similarity(a: &[char], b: &[char]) -> f32 {
    let longest = a.len().max(b.len());
    if longest == 0 {
        return 0.0;
    }
    1.0 - levenshtein(a, b) as f32 / longest as f32
}

/// How similar written words must sound to a term to be worth scoring: short words need to be
/// closer, or every short word would be a candidate.
fn min_similarity(key_len: usize) -> f32 {
    match key_len {
        0..=3 => 0.99,
        4..=5 => 0.7,
        _ => 0.6,
    }
}

/// What to do at a place in the written text.
#[derive(Clone, Debug, PartialEq)]
pub enum Fix {
    /// Write `term` over `words` without asking: the same word in another spelling, or one of
    /// its alternatives.
    Spelling { words: Range<usize>, term: usize },
    /// Ask the host to score: `sequences[0]` is what was written, the rest the term's forms.
    /// With `strict` (the words differ from the term only in case, like the verb "leiden" and
    /// the city "Leiden"), the term has to come closer.
    Score {
        words: Range<usize>,
        term: usize,
        candidate: ScoreCandidate,
        strict: bool,
    },
}

fn starts_sentence(words: &[HypWord], i: usize) -> bool {
    i == 0
        || words[i - 1]
            .word
            .text
            .trim_end_matches(['"', '\'', ')', '”', '’'])
            .ends_with(['.', '?', '!', '…'])
}

fn trailing_punctuation(s: &str) -> &str {
    let keep = s.trim_end_matches(|c: char| !c.is_alphanumeric()).len();
    &s[keep..]
}

/// `term` as it should be written at word `at`: capitalized at the start of a sentence.
pub fn written(term: &str, words: &[HypWord], at: usize) -> String {
    let mut chars = term.chars();
    match chars.next() {
        Some(c) if c.is_lowercase() && starts_sentence(words, at) => {
            c.to_uppercase().chain(chars).collect()
        }
        _ => term.to_string(),
    }
}

/// The ways of writing a form that the model might use: as given and with its first letter in
/// the case of the written words (`upper`), each also with hyphens as spaces or left out.
fn variants(form: &str, upper: bool) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut add = |s: String| {
        if !s.trim().is_empty() && !out.contains(&s) {
            out.push(s);
        }
    };
    for base in [
        form.to_string(),
        form.replace('-', " "),
        form.replace('-', ""),
    ] {
        let mut chars = base.chars();
        if let Some(c) = chars.next() {
            let rest: String = chars.collect();
            add(base.clone());
            if upper {
                add(c.to_uppercase().chain(rest.chars()).collect());
            } else {
                add(c.to_lowercase().chain(rest.chars()).collect());
            }
        }
    }
    out
}

/// Audio added on either side of the candidates for the model's context (3 s).
pub const AUDIO_MARGIN: u64 = 48_000;
/// The stretch scored starts this much before the first written word (0.16 s)…
const LEAD: u64 = 2_560;
/// …and ends this long after the next word starts (0.24 s); the next word's first token is
/// part of every sequence, so they all end at the same place.
const TAIL: u64 = 3_840;
/// Tokens before the candidate given as the decoder's context.
const CONTEXT_TOKENS: usize = 10;
/// At most this many forms of one term per candidate.
const MAX_FORMS: usize = 4;
/// At most this many candidates per utterance. Tunable; measure with `apple-eval … --vocabulary`
/// (`candidates_capped`).
pub const MAX_CANDIDATES: usize = 64;

/// Places in `words` (from `tokens`) where a term may have been misheard. `end_sample` is the
/// end of the utterance's audio. Word times are seconds from the start of the recording.
/// Words sound alike by the sound key for `language` ([`sound_in`]).
pub fn find(
    terms: &[Term],
    pieces: &Pieces,
    words: &[HypWord],
    tokens: &[Token],
    end_sample: u64,
    language: SpokenLanguage,
) -> Vec<Fix> {
    let mut fixes = Vec::new();
    let mut scored: Vec<(f32, Fix)> = Vec::new();
    let mut exact = vec![false; words.len()];
    // Words that already are a term stay as they are.
    for term in terms {
        let n = term.text.split_whitespace().count().max(1);
        for i in 0..words.len().saturating_sub(n - 1) {
            let span: Vec<&str> = words[i..i + n]
                .iter()
                .map(|w| w.word.text.trim_end_matches(|c: char| !c.is_alphanumeric()))
                .collect();
            if span.join(" ") == written(&term.text, words, i) || span.join(" ") == term.text {
                exact[i..i + n].iter_mut().for_each(|e| *e = true);
            }
        }
    }
    // Every span of up to four words, with its keys, once: spans[i][n - 1].
    let spans: Vec<Vec<Span>> = (0..words.len())
        .map(|i| {
            (1..=4.min(words.len() - i))
                .map(|n| Span::new(&words[i..i + n], language))
                .collect()
        })
        .collect();
    for (t, term) in terms.iter().enumerate() {
        let forms: Vec<Form> = std::iter::once(term.text.as_str())
            .chain(term.alternatives.iter().map(String::as_str))
            .map(|f| Form::new(f, language))
            .collect();
        let text_key = plain(&term.text);
        let text_lower = term.text.to_lowercase();
        let max_n = forms.iter().map(|f| f.words).max().unwrap_or(1);
        for i in 0..words.len() {
            for n in 1..=(max_n + 1).min(4) {
                if i + n > words.len() || exact[i..i + n].iter().any(|&e| e) {
                    continue;
                }
                let span = &spans[i][n - 1];
                let said = span.said.as_str();
                // Another spelling of the term (hyphens, spaces), or an alternative. A difference
                // in case only is scored: the same word may be a name and an ordinary word.
                let alternative = forms[1..]
                    .iter()
                    .any(|a| a.plain == span.plain && a.words == n);
                let case_only = span.lower == text_lower;
                if case_only && !alternative {
                    if !pieces.is_empty() {
                        let texts = vec![written(&term.text, words, i)];
                        if let Some(candidate) =
                            candidate(&texts, pieces, words, i..i + n, tokens, end_sample)
                        {
                            scored.push((
                                1.0,
                                Fix::Score {
                                    words: i..i + n,
                                    term: t,
                                    candidate,
                                    strict: true,
                                },
                            ));
                        }
                    }
                    continue;
                }
                if span.plain == text_key || alternative {
                    fixes.push(Fix::Spelling {
                        words: i..i + n,
                        term: t,
                    });
                    continue;
                }
                let best = forms
                    .iter()
                    .filter(|f| n + 1 >= f.words && n <= f.words + 1)
                    .filter_map(|f| {
                        // A different number of words (a compound written apart, or two words
                        // written as one) has to sound closer.
                        let apart = f.words != n;
                        let need = min_similarity(f.sound.len()) + if apart { 0.15 } else { 0.0 };
                        // The edit distance is at least the difference in length.
                        let longest = f.sound.len().max(span.sound.len()).max(1);
                        let bound =
                            1.0 - f.sound.len().abs_diff(span.sound.len()) as f32 / longest as f32;
                        (bound >= need).then(|| (key_similarity(&f.sound, &span.sound), need))
                    })
                    .filter(|(sim, need)| sim >= need)
                    .fold(None::<(f32, f32)>, |acc, x| match acc {
                        Some(a) if a.0 >= x.0 => Some(a),
                        _ => Some(x),
                    });
                let Some((sim, _)) = best else { continue };
                if pieces.is_empty() {
                    continue;
                }
                let upper = said.starts_with(char::is_uppercase);
                let texts: Vec<String> =
                    forms.iter().flat_map(|f| variants(f.text, upper)).collect();
                if let Some(candidate) =
                    candidate(&texts, pieces, words, i..i + n, tokens, end_sample)
                {
                    scored.push((
                        sim,
                        Fix::Score {
                            words: i..i + n,
                            term: t,
                            candidate,
                            strict: false,
                        },
                    ));
                }
            }
        }
    }
    scored.sort_by(|a, b| b.0.total_cmp(&a.0));
    fixes.extend(scored.into_iter().take(MAX_CANDIDATES).map(|(_, f)| f));
    fixes
}

/// Some written words, with the keys `find` compares terms against.
struct Span {
    said: String,
    plain: String,
    lower: String,
    sound: Vec<char>,
}

impl Span {
    fn new(words: &[HypWord], language: SpokenLanguage) -> Span {
        let said = words
            .iter()
            .map(|w| w.word.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let bare = said.trim_end_matches(|c: char| !c.is_alphanumeric());
        let (plain, lower, sound) = (
            plain(bare),
            bare.to_lowercase(),
            sound_in(bare, language).chars().collect(),
        );
        Span {
            said,
            plain,
            lower,
            sound,
        }
    }
}

/// One way of writing a term, with its keys.
struct Form<'a> {
    text: &'a str,
    words: usize,
    plain: String,
    sound: Vec<char>,
}

impl Form<'_> {
    fn new(text: &str, language: SpokenLanguage) -> Form<'_> {
        Form {
            text,
            words: text.split_whitespace().count(),
            plain: plain(text),
            sound: sound_in(text, language).chars().collect(),
        }
    }
}

fn is_punct_token(t: &Token) -> bool {
    let clean = t.text.trim_start_matches(['▁', ' ']);
    !clean.is_empty() && !clean.chars().any(char::is_alphanumeric)
}

/// Scoring `texts` (the term's ways of being written) against `words[span]`.
pub(crate) fn candidate(
    texts: &[String],
    pieces: &Pieces,
    words: &[HypWord],
    span: Range<usize>,
    tokens: &[Token],
    end_sample: u64,
) -> Option<ScoreCandidate> {
    let first = words[span.start].tokens.start;
    let mut last = words[span.end - 1].tokens.end;
    // Trailing punctuation stays, after whichever words are chosen.
    while last > first && is_punct_token(&tokens[last - 1]) {
        last -= 1;
    }
    let ids = |r: Range<usize>| -> Option<Vec<u32>> {
        tokens[r].iter().map(|t| pieces.id(&t.text)).collect()
    };
    let written = ids(first..last)?;
    let mut tail_end = words[span.end - 1].tokens.end;
    let next_start = words.get(span.end).map(|w| w.word.start);
    if tail_end < tokens.len() {
        tail_end += 1; // the next word's first token
    }
    let tail = ids(last..tail_end)?;
    let context = ids(first.saturating_sub(CONTEXT_TOKENS)..first)?;
    let to_sample = |secs: f64| (secs.max(0.0) * crate::SAMPLE_RATE as f64).round() as u64;
    let start_sample = to_sample(words[span.start].word.start).saturating_sub(LEAD);
    let end_sample_scored = match next_start {
        Some(s) => (to_sample(s) + TAIL).min(end_sample),
        None => end_sample,
    };
    if end_sample_scored <= start_sample {
        return None;
    }
    let mut sequences = vec![[written, tail.clone()].concat()];
    for text in texts {
        if let Some(mut seq) = pieces.encode(text) {
            seq.extend(&tail);
            if !sequences.contains(&seq) && sequences.len() <= MAX_FORMS {
                sequences.push(seq);
            }
        }
    }
    if sequences.len() < 2 {
        return None;
    }
    Some(ScoreCandidate {
        start_sample,
        end_sample: end_sample_scored,
        context,
        sequences,
    })
}

/// The audio a job over `candidates` needs: all of them, with [`AUDIO_MARGIN`] around, up to
/// `end_sample` (the end of the utterance).
pub fn job_audio(candidates: &[ScoreCandidate], end_sample: u64) -> crate::SampleRange {
    crate::SampleRange {
        start_sample: candidates
            .iter()
            .map(|x| x.start_sample)
            .min()
            .unwrap_or(0)
            .saturating_sub(AUDIO_MARGIN),
        end_sample: candidates
            .iter()
            .map(|x| x.end_sample + AUDIO_MARGIN)
            .max()
            .unwrap_or(0)
            .min(end_sample),
    }
}

/// How much better than the written words a term scored (log-probability), or `None` if the
/// answer does not fit the candidate.
pub fn gain(candidate: &ScoreCandidate, answer: &[SequenceScores]) -> Option<f32> {
    if answer.len() != candidate.sequences.len() {
        return None;
    }
    let scores: Vec<f32> = candidate
        .sequences
        .iter()
        .zip(answer)
        .map(|(seq, s)| viterbi(seq.len(), s))
        .collect();
    let best = scores[1..]
        .iter()
        .copied()
        .fold(f32::NEG_INFINITY, f32::max);
    (scores[0].is_finite() && best.is_finite()).then_some(best - scores[0])
}

/// Writes `term` over `words[range]`, keeping their times and the last word's punctuation.
pub fn replace(words: &mut Vec<HypWord>, range: Range<usize>, term: &str) {
    let text = written(term, words, range.start);
    let span = &words[range.clone()];
    let punct = trailing_punctuation(&span[span.len() - 1].word.text).to_string();
    let (start, end) = (span[0].word.start, span[span.len() - 1].word.end);
    let confidence = span.iter().map(|w| w.word.confidence).sum::<f32>() / span.len() as f32;
    let tokens = span[0].tokens.start..span[span.len() - 1].tokens.end;
    let parts: Vec<&str> = text.split_whitespace().collect();
    let new: Vec<HypWord> = if parts.len() == span.len() {
        parts
            .iter()
            .zip(span)
            .map(|(p, w)| HypWord {
                word: Word {
                    text: p.to_string(),
                    ..w.word.clone()
                },
                tokens: w.tokens.clone(),
            })
            .collect()
    } else {
        let total: usize = parts
            .iter()
            .map(|p| p.chars().count())
            .sum::<usize>()
            .max(1);
        let mut at = start;
        parts
            .iter()
            .map(|p| {
                let len = (end - start) * p.chars().count() as f64 / total as f64;
                let w = HypWord {
                    word: Word {
                        text: p.to_string(),
                        start: at,
                        end: at + len,
                        confidence,
                        edited: false,
                    },
                    tokens: tokens.clone(),
                };
                at += len;
                w
            })
            .collect()
    };
    let n = new.len();
    words.splice(range.clone(), new);
    if let Some(last) = words.get_mut(range.start + n - 1) {
        last.word.text.push_str(&punct);
        last.word.end = end;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NL: SpokenLanguage = SpokenLanguage::Nl;

    fn pieces() -> Pieces {
        let list: Vec<String> = [
            "<unk>", " ", "a", "d", "e", "f", "h", "i", "l", "m", "n", "o", "p", "r", "s", "t",
            "u", "w", " w", "or", " wor", "de", "den", " worden", "dt", " wordt", ".", " h",
            " het", " s", " si", " sim", " simp", " simpe", " simpel", "oo", " woo", " woor",
            " woorden", "W",
        ]
        .iter()
        .map(|s| s.to_string())
        .collect();
        Pieces::new(&list)
    }

    #[test]
    fn terms_are_split_by_merge_order() {
        let p = pieces();
        // " w" (18) and "or" (19) before " wor" (20), "de" (21) and "den" (22): " worden".
        let id = |t: &str| p.id(t).unwrap();
        assert_eq!(p.encode("worden").unwrap(), vec![id(" worden")]);
        assert_eq!(p.encode("wordt").unwrap(), vec![id(" wordt")]);
        // "e"+"n" is no piece, so "den" never forms in "deen".
        assert_eq!(
            p.encode("deen").unwrap(),
            vec![id(" "), id("de"), id("e"), id("n")]
        );
        assert!(p.encode("xyz").is_none());
        assert_eq!(p.id("▁worden"), p.id(" worden"));
    }

    #[test]
    fn sound_keys_join_spellings_that_sound_alike() {
        assert_eq!(sound("Cesium"), sound("sesium"));
        assert_eq!(sound("ruggengraat"), sound("ruggengraad"));
        assert_eq!(sound("Lijden"), sound("leiden"));
        assert!(similarity("FluidAudio", "fluid audio") > 0.99);
        assert!(similarity("Layton", "lethon") > 0.6);
        assert!(similarity("Simplon", "tafel") < 0.4);
    }

    #[test]
    fn english_sound_keys_join_spellings_that_sound_alike() {
        let en = SpokenLanguage::En;
        for (a, b) in [
            ("Philips", "Filips"),
            ("Catherine", "Katherine"),
            ("Smith", "Smyth"),
            ("Knight", "Nite"),
            ("Cyrus", "Sirus"),
        ] {
            assert_eq!(sound_in(a, en), sound_in(b, en), "{a} and {b}");
        }
        assert!(similarity_in("Stephen", "Steven", en) >= 0.8);
        assert!(similarity_in("Smith", "Jones", en) < 0.6);
    }

    #[test]
    fn the_dutch_key_is_the_default() {
        for word in [
            "Cesium",
            "sesium",
            "ruggengraat",
            "ruggengraad",
            "Lijden",
            "leiden",
            "FluidAudio",
            "fluid audio",
            "Layton",
            "lethon",
            "Simplon",
            "tafel",
            "Schiphol",
            "Gerrit",
            "Cherrit",
        ] {
            assert_eq!(sound_in(word, NL), sound(word), "{word}");
            assert_eq!(
                similarity_in(word, "Simplon", NL),
                similarity(word, "Simplon")
            );
        }
        assert_eq!(SpokenLanguage::default(), NL);
    }

    #[test]
    fn the_english_key_separates_what_dutch_joins() {
        // Dutch reads "ch" as "g"; English as "sh".
        assert_eq!(sound_in("Gerrit", NL), sound_in("Cherrit", NL));
        let en = SpokenLanguage::En;
        assert_ne!(sound_in("Gerrit", en), sound_in("Cherrit", en));
    }

    #[test]
    fn an_english_word_list_finds_english_sound_alikes() {
        // Every letter is a piece, so both spellings can be encoded.
        let mut list: Vec<String> = vec![" ".into()];
        list.extend(('a'..='z').chain('A'..='Z').map(String::from));
        let p = Pieces::new(&list);
        let words: Vec<Word> = ["we", "bought", "Philips", "lamps"]
            .iter()
            .enumerate()
            .map(|(i, w)| Word {
                text: w.to_string(),
                start: i as f64,
                end: i as f64 + 0.8,
                confidence: 0.9,
                edited: false,
            })
            .collect();
        let (words, tokens) = crate::corrections::tokenize(&words, &p);
        let fixes = find(
            &[term("Filips", &[])],
            &p,
            &words,
            &tokens,
            16_000 * 4,
            SpokenLanguage::En,
        );
        let filips = p.encode("Filips").unwrap();
        let found = fixes.iter().any(|f| match f {
            Fix::Score {
                words, candidate, ..
            } => {
                *words == (2..3)
                    && candidate.sequences[1..]
                        .iter()
                        .any(|s| s.starts_with(&filips))
            }
            Fix::Spelling { .. } => false,
        });
        assert!(found, "{fixes:?}");
    }

    fn lattice(emit_best: &[usize], frames: usize, tokens: usize) -> SequenceScores {
        // Token k is emitted at frame emit_best[k] with log-prob 0, everywhere else -10;
        // blank costs nothing except at a frame where the next token is due.
        let width = tokens + 1;
        let mut emit = vec![-10.0; frames * width];
        let mut blank = vec![0.0; frames * width];
        for (k, &f) in emit_best.iter().enumerate() {
            emit[f * width + k] = 0.0;
            blank[f * width + k] = -5.0;
        }
        SequenceScores { emit, blank }
    }

    #[test]
    fn viterbi_follows_the_best_alignment() {
        assert_eq!(viterbi(2, &lattice(&[1, 3], 5, 2)), 0.0);
        // A token that never fits costs its emission.
        let s = lattice(&[1], 5, 2);
        assert_eq!(viterbi(2, &s), -10.0);
        // A lattice that does not match the sequence's length.
        assert_eq!(viterbi(3, &s), f32::NEG_INFINITY);
    }

    fn hyp(words: &[&str]) -> (Vec<HypWord>, Vec<Token>) {
        let mut tokens = Vec::new();
        let mut out = Vec::new();
        for (i, w) in words.iter().enumerate() {
            let start = tokens.len();
            tokens.push(Token {
                text: format!(" {}", w.trim_end_matches('.')),
                start: i as f64,
                end: i as f64 + 0.8,
                confidence: 0.9,
            });
            if w.ends_with('.') {
                tokens.push(Token {
                    text: ".".into(),
                    start: i as f64 + 0.8,
                    end: i as f64 + 0.8,
                    confidence: 0.9,
                });
            }
            out.push(HypWord {
                word: Word {
                    text: w.to_string(),
                    start: i as f64,
                    end: i as f64 + 0.8,
                    confidence: 0.9,
                    edited: false,
                },
                tokens: start..tokens.len(),
            });
        }
        (out, tokens)
    }

    fn term(text: &str, alternatives: &[&str]) -> Term {
        Term {
            text: text.into(),
            alternatives: alternatives.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn another_spelling_or_an_alternative_is_fixed_without_scoring() {
        let (words, tokens) = hyp(&[
            "we",
            "gebruiken",
            "fluid",
            "audio",
            "in",
            "midden",
            "oosten.",
        ]);
        let terms = [
            term("FluidAudio", &["fluid audio"]),
            term("Midden-Oosten", &[]),
        ];
        let fixes = find(&terms, &Pieces::default(), &words, &tokens, 16_000 * 6, NL);
        assert_eq!(
            fixes,
            vec![
                Fix::Spelling {
                    words: 2..4,
                    term: 0
                },
                Fix::Spelling {
                    words: 5..7,
                    term: 1
                },
            ]
        );
        let mut words = words;
        replace(&mut words, 5..7, "Midden-Oosten");
        replace(&mut words, 2..4, "FluidAudio");
        let text: Vec<&str> = words.iter().map(|w| w.word.text.as_str()).collect();
        assert_eq!(
            text,
            ["we", "gebruiken", "FluidAudio", "in", "Midden-Oosten."]
        );
        // The term takes the time of the words it replaces.
        assert_eq!((words[2].word.start, words[2].word.end), (2.0, 3.8));
    }

    #[test]
    fn a_difference_in_case_only_is_scored_strictly() {
        let p = pieces();
        let (words, tokens) = hyp(&["het", "worden", "simpel"]);
        let fixes = find(&[term("Worden", &[])], &p, &words, &tokens, 16_000 * 3, NL);
        let [Fix::Score {
            candidate,
            strict: true,
            ..
        }] = fixes.as_slice()
        else {
            panic!("one strict candidate: {fixes:?}");
        };
        // Only the term as written there, not its other cases.
        assert_eq!(candidate.sequences.len(), 2);
    }

    #[test]
    fn words_that_already_are_a_term_are_left_alone() {
        let (words, tokens) = hyp(&["Simplon", "zei", "het."]);
        let fixes = find(
            &[term("Simplon", &[])],
            &pieces(),
            &words,
            &tokens,
            16_000 * 3,
            NL,
        );
        assert!(fixes.is_empty());
    }

    #[test]
    fn a_term_is_capitalized_at_the_start_of_a_sentence() {
        let (mut words, _) = hyp(&["Klaar.", "worden", "we"]);
        replace(&mut words, 1..2, "wordt");
        assert_eq!(words[1].word.text, "Wordt");
    }

    #[test]
    fn similar_words_are_scored_against_the_term() {
        let p = pieces();
        let (words, tokens) = hyp(&["het", "woorden", "simpel"]);
        let fixes = find(&[term("worden", &[])], &p, &words, &tokens, 16_000 * 3, NL);
        let [Fix::Score {
            words: range,
            candidate,
            strict: false,
            ..
        }] = fixes.as_slice()
        else {
            panic!("one candidate: {fixes:?}");
        };
        assert_eq!(*range, 1..2);
        let id = |t: &str| p.id(t).unwrap();
        // What was written, then the term, each followed by the next word's first token so
        // that both end at the same place.
        // The term as written there: lowercase, like the written word.
        assert_eq!(
            candidate.sequences,
            vec![
                vec![id(" woorden"), id(" simpel")],
                vec![id(" worden"), id(" simpel")]
            ]
        );
        assert_eq!(candidate.context, vec![id(" het")]);
        // From just before the word to just after the next one starts.
        assert_eq!(candidate.start_sample, 16_000 - LEAD);
        assert_eq!(candidate.end_sample, 2 * 16_000 + TAIL);
    }

    #[test]
    fn gain_compares_the_term_with_what_was_written() {
        let candidate = ScoreCandidate {
            start_sample: 0,
            end_sample: 16_000,
            context: vec![],
            sequences: vec![vec![1, 2], vec![3]],
        };
        let written = lattice(&[1], 4, 2); // the second token never fits: -10
        let term = lattice(&[2], 4, 1);
        assert_eq!(gain(&candidate, &[written, term]), Some(10.0));
        assert_eq!(gain(&candidate, &[]), None);
    }
}
