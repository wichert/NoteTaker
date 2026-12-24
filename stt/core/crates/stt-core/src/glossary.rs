//! Finding the names and terms in a meeting's documents, for a word list (ADR 0010 section 4).
//!
//! Two ways, and the core decides (the pattern of ADR 0007):
//! - **The rules** ([`terms_from_text`]): pure, instant, and shared by every host. Names inside
//!   sentences, names of several words with their particles ("Marieke van der Steen"),
//!   abbreviations and words of an odd shape ("KPI", "A27", "FluidAudio"), and long words the
//!   speech model doesn't know, by how its tokenizer splits them ([`Pieces`]).
//! - **The language model**, where the host has one ([`GlossarySearch`]): the core asks for it
//!   per block of text ([`LlmJob`] of kind [`LlmTask::Terms`], answered in the shape of
//!   [`GLOSSARY_SCHEMA`]), and checks every word it gives: it must be in the text as written,
//!   short, without numbers, and not a word the speech model writes right anyway.
//!
//! Links, mail addresses and file names are taken out of the text before either looks at it
//! (`links.rs`): a word that is only in one of those is not in the text.
//!
//! Both are ranked the same way (names of several words, then names, then the rest; then how
//! often; headings count extra) and cut at [`MAX_DOCUMENT_TERMS`]. The constants are tunable:
//! measure with `apple-eval terms` and `eval/vocab.py coverage`.

use crate::language::{self, SpokenLanguage};
use crate::links::{is_domain, without_links, LEFT_OUT};
use crate::suggestions::{LlmAnswer, LlmJob, LlmTask};
use crate::text::ends_sentence;
use crate::vocabulary::Pieces;
use serde::{Deserialize, Serialize};
use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};

/// At most this many words from documents per recording (ADR 0010 section 4).
pub const MAX_DOCUMENT_TERMS: usize = 300;
/// The JSON the language model answers with: `{"terms": ["…"]}`, words as they are in the text.
pub const GLOSSARY_SCHEMA: &str = r#"{"type":"object","properties":{"terms":{"type":"array","maxItems":40,"items":{"type":"string"}}},"required":["terms"]}"#;
/// Words per block given to the language model, cut at line breaks.
pub const BLOCK_WORDS: usize = 350;
/// A block that is too long for the model is asked again in halves only if it has at least
/// twice this many words.
const MIN_BLOCK_WORDS: usize = 40;
/// A line of at most this many words that doesn't end in "." is a heading or agenda item.
const HEADING_MAX_WORDS: usize = 8;
/// An occurrence in a heading counts this much extra in the ranking.
const HEADING_BONUS: u32 = 2;
/// Ordinary words (not abbreviations) shorter than this are never terms.
const MIN_LETTERS: usize = 3;
/// At most this many particles in a row join the words of a name.
const MAX_PARTICLES: usize = 3;
/// Terms have at most this many words: `vocabulary::find` looks at spans of at most four.
const MAX_TERM_WORDS: usize = 4;
/// A name "First van der Last" also gives "Van der Last": people are often called by it.
const SURNAME_ALONE: bool = true;
/// The pieces rule looks at words of at least this many letters…
const UNKNOWN_MIN_LETTERS: usize = 8;
/// …that the tokenizer cuts into at least this many pieces…
const UNKNOWN_MIN_PIECES: usize = 4;
/// …or into three or more pieces this short on average (letters per piece).
const UNKNOWN_SHORT_PIECE_LETTERS: f32 = 3.5;

/// Why a word was taken.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "snake_case")]
pub enum TermReason {
    /// A name of several words ("Marieke van der Steen", "Raad van State").
    Names,
    /// A capitalized word inside a sentence, or at its start when there is more to go on.
    Name,
    /// The surname with its particle, from a full name ("Van der Steen").
    SurnameAlone,
    /// Two to six capitals ("KPI", "RIVM", "EU").
    Abbreviation,
    /// Capitals inside a word, letters and digits, or a hyphen with a name or abbreviation
    /// ("FluidAudio", "A27", "AERIUS-berekening").
    Shape,
    /// A long word the speech model doesn't know ("omgevingsplanactiviteit").
    Unknown,
    /// Given by the language model, and checked.
    Model,
}

impl TermReason {
    /// Names of several words first, then single names, then the rest.
    fn tier(self) -> u8 {
        match self {
            TermReason::Names => 0,
            TermReason::Name | TermReason::SurnameAlone => 1,
            _ => 2,
        }
    }
}

/// A word or name found in a document.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct FoundTerm {
    /// As written in the text.
    pub text: String,
    /// How often it occurs.
    pub count: u32,
    /// Why it was taken (the best reason, if there are several).
    pub reason: TermReason,
    /// Whether it occurs in a heading or agenda item.
    pub heading: bool,
}

/// What became of a word the language model gave, for evaluation.
#[derive(Clone, Debug, PartialEq)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Record))]
pub struct TermVerdict {
    /// The word as the model gave it.
    pub text: String,
    /// "kept", or why not.
    pub verdict: String,
}

/// The names and terms in `text` by the rules (see the module notes), ranked and cut at
/// [`MAX_DOCUMENT_TERMS`]. `pieces` are the speech model's token pieces; without them the
/// pieces rule is off.
pub fn terms_from_text(text: &str, pieces: &Pieces, language: SpokenLanguage) -> Vec<FoundTerm> {
    let doc = Doc::new(text, language);
    let mut terms = doc.rules(pieces, language);
    rank(&mut terms);
    terms.truncate(MAX_DOCUMENT_TERMS);
    terms.into_iter().map(|r| r.term).collect()
}

/// The terms of several documents as one list: a text found in several adds up its counts,
/// keeps its best reason, and is a heading if it is one anywhere. Ranked, and cut at `limit`.
pub fn merge_terms(lists: &[Vec<FoundTerm>], limit: usize) -> Vec<FoundTerm> {
    let mut out: Vec<Ranked> = Vec::new();
    let mut at: HashMap<String, usize> = HashMap::new();
    for term in lists.iter().flatten() {
        let first = out.len();
        add(&mut out, &mut at, term.clone(), first);
    }
    rank(&mut out);
    out.truncate(limit);
    out.into_iter().map(|r| r.term).collect()
}

/// A term, and where it first occurs (for ties in the ranking).
#[derive(Clone, Debug)]
struct Ranked {
    term: FoundTerm,
    first: usize,
}

/// Adds an occurrence (or a list's term) to `out`, by exact text.
fn add(out: &mut Vec<Ranked>, at: &mut HashMap<String, usize>, term: FoundTerm, first: usize) {
    match at.get(&term.text) {
        Some(&i) => {
            let r = &mut out[i];
            r.term.count += term.count;
            r.term.heading |= term.heading;
            if (term.reason as u8) < (r.term.reason as u8) {
                r.term.reason = term.reason;
            }
            r.first = r.first.min(first);
        }
        None => {
            at.insert(term.text.clone(), out.len());
            out.push(Ranked { term, first });
        }
    }
}

fn rank(terms: &mut [Ranked]) {
    terms.sort_by_key(|r| {
        let score = r.term.count + if r.term.heading { HEADING_BONUS } else { 0 };
        (r.term.reason.tier(), Reverse(score), r.first)
    });
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Class {
    /// Two to six capitals and digits.
    Abbrev,
    /// Capitals inside, letters and digits, or a hyphen with a name.
    Shape,
    /// Capitalized.
    Cap,
    /// Joins the words of a name ("van", "der").
    Particle,
    /// Any other word.
    Other,
    /// Never a term (numbers, what was left out, common words, short words), and ends a name.
    Excluded,
}

impl Class {
    fn member(self) -> bool {
        matches!(self, Class::Abbrev | Class::Shape | Class::Cap)
    }
}

/// A word of the text.
#[derive(Debug)]
struct Tok {
    /// Without the punctuation around it.
    core: String,
    class: Class,
    /// Byte offset in [`Doc::flat`].
    at: usize,
    line: usize,
    sentence_start: bool,
    /// Followed by punctuation (or an opening bracket): a name doesn't go on after it.
    ends_run: bool,
    /// Starts with an opening bracket or quote: a name doesn't go on into it.
    opens: bool,
    capitalized: bool,
}

struct Line {
    /// Byte range in [`Doc::flat`].
    start: usize,
    end: usize,
    heading: bool,
}

/// A document cut into lines and words.
struct Doc {
    /// The text with its whitespace normalized: lines and words joined by single spaces.
    /// [`LEFT_OUT`] stands for each word of a link, mail address or file name.
    flat: String,
    lines: Vec<Line>,
    toks: Vec<Tok>,
    /// The words that are capitalized inside a sentence somewhere (names, abbreviations and
    /// shapes that start with a capital).
    cap_inside: HashSet<String>,
}

const BULLETS: [char; 5] = ['-', '•', '*', '–', '·'];

/// What ends a line: also a carriage return on its own, a page break (PDF text) and a line
/// separator (a soft line break in a Word document, as `NSAttributedString` reads it).
const LINE_BREAKS: [char; 7] = [
    '\n', '\r', '\u{0b}', '\u{0c}', '\u{85}', '\u{2028}', '\u{2029}',
];

/// A numbered list marker: "1.", "12)", "a)", and "3.1" or "3.1." for sub-items.
fn numbered(w: &str) -> bool {
    let b = w.as_bytes();
    if b.len() == 2 && b[0].is_ascii_lowercase() && b[1] == b')' {
        return true;
    }
    let body = w.strip_suffix(['.', ')']).unwrap_or(w);
    let groups: Vec<&str> = body.split('.').collect();
    groups
        .iter()
        .all(|g| !g.is_empty() && g.len() <= 3 && g.bytes().all(|c| c.is_ascii_digit()))
        && (body.len() < w.len() || groups.len() > 1)
}

/// Where the line's words start after a list marker, and whether it has one.
fn marker(words: &[&str]) -> (usize, bool) {
    let first = words[0];
    let mut chars = first.chars();
    let c = chars.next().unwrap_or(' ');
    if BULLETS.contains(&c) {
        let rest = chars.as_str();
        if rest.is_empty() {
            return (1, true);
        }
        // A bullet stuck to its word ("•Opening"); the word's core leaves it out.
        if c != '-' && c != '*' && rest.starts_with(char::is_alphanumeric) {
            return (0, true);
        }
        return (0, false);
    }
    if words.len() > 1 && numbered(first) {
        return (1, true);
    }
    (0, false)
}

/// A word without the punctuation around it. "'t" and "'s-Hertogenbosch" keep their
/// apostrophe.
fn core_of(w: &str) -> &str {
    let end = w.trim_end_matches(|c: char| !c.is_alphanumeric());
    if let Some(rest) = end.strip_prefix(['\'', '’']) {
        let r = rest.to_lowercase();
        if r == "t" || r == "s" || r.starts_with("s-") {
            return end;
        }
    }
    end.trim_start_matches(|c: char| !c.is_alphanumeric())
}

fn letters(s: &str) -> usize {
    s.chars().filter(|c| c.is_alphabetic()).count()
}

/// Numbers, amounts, dates and times (no letters), document numbers ("2024-117a",
/// "BW/2024/117": a separator, a group of digits only, at least as many digits as letters),
/// and ordinals,
/// units and times ("12e", "5km", "14u30": digits first, no capitals).
fn number_like(core: &str) -> bool {
    let letters = letters(core);
    if letters == 0 {
        return true;
    }
    let digits = core.chars().filter(char::is_ascii_digit).count();
    if digits == 0 {
        return false;
    }
    // A group of digits only between the separators: "A2/A27" and "A12-A20" are roads.
    let digit_group = core
        .split(['-', '/', '.'])
        .any(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()));
    if core.contains(['-', '/', '.']) && digit_group && digits >= letters {
        return true;
    }
    core.starts_with(|c: char| c.is_ascii_digit()) && !core.chars().any(char::is_uppercase)
}

/// Two to six capitals, digits allowed ("KPI", "EU", "A27", "R&D").
fn is_abbreviation(core: &str) -> bool {
    (2..=6).contains(&core.chars().count())
        && core
            .chars()
            .all(|c| c.is_uppercase() || c.is_ascii_digit() || c == '&')
        && core.chars().any(char::is_uppercase)
}

/// The first letter a capital, and lowercase after it.
fn is_cap(core: &str) -> bool {
    core.starts_with(char::is_uppercase) && core.chars().skip(1).any(char::is_lowercase)
}

/// "FluidAudio", "iPhone"; "A27", "Q3-plan"; "AERIUS-berekening", "Houten-Noord".
fn is_shape(core: &str) -> bool {
    if core.chars().skip(1).any(char::is_uppercase) && core.chars().any(char::is_lowercase) {
        return true;
    }
    if core.chars().any(char::is_alphabetic) && core.chars().any(|c| c.is_ascii_digit()) {
        return true;
    }
    let parts: Vec<&str> = core.split('-').filter(|p| !p.is_empty()).collect();
    parts.len() > 1
        && (is_abbreviation(parts[0]) || parts[1..].iter().any(|p| is_cap(p) || is_abbreviation(p)))
}

fn classify(raw: &str, core: &str, language: SpokenLanguage) -> Class {
    if raw.contains('@') || core.contains(['=', LEFT_OUT]) {
        return Class::Excluded;
    }
    if number_like(core) {
        return Class::Excluded;
    }
    let lower = core.to_lowercase().replace('’', "'");
    if language::particles(language).contains(&lower.as_str()) {
        return Class::Particle;
    }
    if language::common(language).contains(&lower.as_str())
        || language::titles(language).contains(&lower.as_str())
    {
        return Class::Excluded;
    }
    if is_abbreviation(core) {
        return Class::Abbrev;
    }
    // Abbreviations joined by a hyphen ("A12-A20") are a shape, however few their letters.
    let joined_abbreviations = core.contains('-') && core.split('-').all(is_abbreviation);
    if letters(core) < MIN_LETTERS && !joined_abbreviations {
        return Class::Excluded;
    }
    if is_shape(core) {
        return Class::Shape;
    }
    if is_cap(core) {
        return Class::Cap;
    }
    Class::Other
}

/// The parts of a word split at "/" ("Houten/Utrecht"), except in handles ("@…") and
/// document numbers ("BW/2024/117"), with their byte offsets in the word.
fn parts(w: &str) -> Vec<(&str, usize)> {
    if w.contains('@') || number_like(core_of(w)) {
        return vec![(w, 0)];
    }
    let mut out = Vec::new();
    let mut from = 0;
    for part in w.split('/') {
        if !part.is_empty() {
            out.push((part, from));
        }
        from += part.len() + 1;
    }
    out
}

impl Doc {
    fn new(text: &str, language: SpokenLanguage) -> Doc {
        let mut doc = Doc {
            flat: String::new(),
            lines: Vec::new(),
            toks: Vec::new(),
            cap_inside: HashSet::new(),
        };
        // A link that ran to the end of the line before, which may go on in this one.
        let mut broken = None;
        for raw_line in text.replace("\r\n", "\n").split(LINE_BREAKS) {
            let words: Vec<&str> = raw_line.split_whitespace().collect();
            if words.is_empty() {
                broken = None;
                continue;
            }
            let (skip, marked) = marker(&words);
            let words = without_links(&words, skip, marked, &mut broken, language);
            if !doc.flat.is_empty() {
                doc.flat.push(' ');
            }
            let start = doc.flat.len();
            let mut offsets = Vec::with_capacity(words.len());
            for (i, w) in words.iter().enumerate() {
                if i > 0 {
                    doc.flat.push(' ');
                }
                offsets.push(doc.flat.len());
                doc.flat.push_str(w);
            }
            let heading = marked
                || (words.len() - skip <= HEADING_MAX_WORDS && !raw_line.trim_end().ends_with('.'));
            let line = doc.lines.len();
            doc.lines.push(Line {
                start,
                end: doc.flat.len(),
                heading,
            });
            // The first word of a line starts a sentence, and so does the word after only
            // numbers ("3.1 Verkeer", "14:00 Opening").
            let mut starts = true;
            for (i, w) in words.iter().enumerate().skip(skip) {
                let parts = parts(w);
                let n = parts.len();
                for (k, (part, offset)) in parts.into_iter().enumerate() {
                    let core = core_of(part);
                    let class = classify(part, core, language);
                    let tok = Tok {
                        core: core.to_string(),
                        class,
                        at: offsets[i] + offset,
                        line,
                        sentence_start: starts,
                        ends_run: k + 1 < n || !part.ends_with(char::is_alphanumeric),
                        opens: part
                            .starts_with(|c: char| !c.is_alphanumeric() && c != '\'' && c != '’'),
                        capitalized: core.starts_with(char::is_uppercase),
                    };
                    if class.member() && tok.capitalized && !starts {
                        doc.cap_inside.insert(tok.core.clone());
                    }
                    let closed = part.trim_end_matches(['"', '\'', ')', ']', '”', '’', '»']);
                    // "dhr." and "Dr." end no sentence: the name after them is inside one.
                    let title = language::titles(language).contains(&core.to_lowercase().as_str());
                    starts = (ends_sentence(part) && !title)
                        || closed.ends_with(':')
                        || (starts && letters(core) == 0);
                    doc.toks.push(tok);
                }
            }
        }
        doc
    }

    /// The runs of capitalized words joined by particles on each line (rule 5), as token
    /// indices.
    fn runs(&self, language: SpokenLanguage) -> Vec<Vec<usize>> {
        let connectors = language::connectors(language);
        let mut out = Vec::new();
        let mut run: Vec<usize> = Vec::new();
        for (i, t) in self.toks.iter().enumerate() {
            if run
                .last()
                .is_some_and(|&j| self.toks[j].line != t.line || t.opens)
            {
                self.flush(&mut run, &mut out, language);
            }
            match t.class {
                Class::Abbrev | Class::Shape | Class::Cap => run.push(i),
                Class::Particle => {
                    let lower = t.core.to_lowercase();
                    let connector = connectors.contains(&lower.as_str());
                    let has_member = run.iter().any(|&j| self.toks[j].class.member());
                    let trailing = run
                        .iter()
                        .rev()
                        .take_while(|&&j| self.toks[j].class == Class::Particle)
                        .count();
                    let joins = if run.is_empty() {
                        // A name may start with a capitalized particle ("Van der Steen").
                        t.capitalized && !connector
                    } else if connector {
                        // "and" and "for" only between two capitalized words.
                        let next = self.toks.get(i + 1);
                        has_member
                            && !t.capitalized
                            && !t.ends_run
                            && self.toks[run[run.len() - 1]].class == Class::Cap
                            && next.is_some_and(|n| {
                                n.line == t.line && n.class == Class::Cap && !n.opens
                            })
                    } else {
                        trailing < MAX_PARTICLES
                    };
                    if joins {
                        run.push(i);
                    } else {
                        self.flush(&mut run, &mut out, language);
                        if t.capitalized && !connector {
                            run.push(i);
                        }
                    }
                }
                Class::Other | Class::Excluded => self.flush(&mut run, &mut out, language),
            }
            if t.ends_run {
                self.flush(&mut run, &mut out, language);
            }
        }
        self.flush(&mut run, &mut out, language);
        out
    }

    /// Ends a run: trailing particles are dropped, and so is a leading capitalized particle at
    /// a sentence start unless another particle follows ("De Vries zegt" gives "Vries", "Van
    /// der Steen" stays). A particle that starts no name ("In de Raad van State", "Op de
    /// A27") is dropped at a sentence start with the particles after it.
    fn flush(&self, run: &mut Vec<usize>, out: &mut Vec<Vec<usize>>, language: SpokenLanguage) {
        let mut r = std::mem::take(run);
        let particle = |j: &usize| self.toks[*j].class == Class::Particle;
        while r.last().is_some_and(particle) {
            r.pop();
        }
        if r.is_empty() {
            return;
        }
        let first = &self.toks[r[0]];
        if first.class == Class::Particle && first.sentence_start {
            let starts_no_name =
                language::not_surnames(language).contains(&first.core.to_lowercase().as_str());
            if starts_no_name {
                let n = r.iter().take_while(|j| particle(j)).count();
                r.drain(..n);
            } else if r.get(1).is_none_or(|j| !particle(j)) {
                r.remove(0);
            }
        }
        out.push(r);
    }

    fn heading(&self, tok: usize) -> bool {
        self.lines[self.toks[tok].line].heading
    }

    fn text(&self, toks: &[usize]) -> String {
        toks.iter()
            .map(|&j| self.toks[j].core.as_str())
            .collect::<Vec<_>>()
            .join(" ")
    }

    /// The rules' terms, by exact text, not ranked.
    fn rules(&self, pieces: &Pieces, language: SpokenLanguage) -> Vec<Ranked> {
        let mut out = Vec::new();
        let mut at = HashMap::new();
        let mut found = |text: String, reason: TermReason, tok: usize| {
            let term = FoundTerm {
                text,
                count: 1,
                reason,
                heading: self.heading(tok),
            };
            add(&mut out, &mut at, term, self.toks[tok].at);
        };
        let connector = |j: usize| {
            self.toks[j].class == Class::Particle
                && language::connectors(language).contains(&self.toks[j].core.as_str())
        };
        for run in self.runs(language) {
            // "Alice and Bob", "Alice Smith and Bob Jones": the names on either side of a
            // connector are terms of their own, and no piece is cut across a connector. The
            // whole is kept too when each side is one word ("Department for Transport").
            let sides: Vec<&[usize]> = run
                .split(|&j| connector(j))
                .filter(|s| !s.is_empty())
                .collect();
            if sides.len() > 1 && run.len() <= MAX_TERM_WORDS && sides.iter().all(|s| s.len() == 1)
            {
                found(self.text(&run), TermReason::Names, run[0]);
            }
            for piece in sides
                .into_iter()
                .flat_map(|side| cut(side, |j| self.toks[j].class == Class::Particle))
            {
                if let [only] = piece {
                    let t = &self.toks[*only];
                    let reason = match t.class {
                        Class::Abbrev => Some(TermReason::Abbreviation),
                        Class::Shape => Some(TermReason::Shape),
                        // At a line or sentence start the capital says little: taken only if
                        // it is capitalized inside a sentence elsewhere, or not a known word
                        // (nor a domain: "Example.nl").
                        Class::Cap
                            if !t.sentence_start
                                || self.cap_inside.contains(&t.core)
                                || (spelled(&t.core, pieces) == Spelled::Unknown
                                    && !is_domain(&t.core)) =>
                        {
                            Some(TermReason::Name)
                        }
                        _ => None,
                    };
                    if let Some(reason) = reason {
                        found(t.core.clone(), reason, *only);
                    }
                    continue;
                }
                found(self.text(piece), TermReason::Names, piece[0]);
                let second = &self.toks[piece[1]];
                if SURNAME_ALONE
                    && self.toks[piece[0]].class == Class::Cap
                    && second.class == Class::Particle
                    && !language::not_surnames(language)
                        .contains(&second.core.to_lowercase().as_str())
                {
                    found(
                        capitalize(&self.text(&piece[1..])),
                        TermReason::SurnameAlone,
                        piece[1],
                    );
                }
                // Abbreviations and shapes are taken anywhere, also inside a name.
                for &j in piece {
                    match self.toks[j].class {
                        Class::Abbrev => {
                            found(self.toks[j].core.clone(), TermReason::Abbreviation, j)
                        }
                        Class::Shape => found(self.toks[j].core.clone(), TermReason::Shape, j),
                        _ => {}
                    }
                }
            }
        }
        // Long lowercase words the speech model doesn't know (jargon).
        for (j, t) in self.toks.iter().enumerate() {
            if t.class == Class::Other
                && t.core.chars().all(char::is_alphabetic)
                && !t.core.chars().any(char::is_uppercase)
                && spelled(&t.core, pieces) == Spelled::Unknown
            {
                found(t.core.clone(), TermReason::Unknown, j);
            }
        }
        out
    }

    /// Where `text` occurs in the text, as written, on word boundaries and within a line.
    fn occurrences(&self, text: &str) -> Vec<usize> {
        let flat = &self.flat;
        flat.match_indices(text)
            .filter(|(i, _)| {
                let before = flat[..*i].chars().next_back();
                let after = flat[i + text.len()..].chars().next();
                !before.is_some_and(char::is_alphanumeric)
                    && !after.is_some_and(char::is_alphanumeric)
                    && self.line_at(*i).is_some_and(|l| i + text.len() <= l.end)
            })
            .map(|(i, _)| i)
            .collect()
    }

    /// The line that holds the byte offset `at` of [`Doc::flat`].
    fn line_at(&self, at: usize) -> Option<&Line> {
        let line = self.lines.partition_point(|l| l.start <= at);
        line.checked_sub(1).map(|l| &self.lines[l])
    }

    /// Whether the byte offset `at` of [`Doc::flat`] is on a heading line.
    fn heading_at(&self, at: usize) -> bool {
        self.line_at(at).is_some_and(|l| l.heading)
    }
}

/// Cuts a run of more than [`MAX_TERM_WORDS`] greedily into pieces that don't end with a
/// particle; pieces after the first don't begin with one either.
fn cut(run: &[usize], particle: impl Fn(usize) -> bool) -> Vec<&[usize]> {
    if run.len() <= MAX_TERM_WORDS {
        return vec![run];
    }
    let mut out = Vec::new();
    let mut i = 0;
    while i < run.len() {
        let mut j = (i + MAX_TERM_WORDS).min(run.len());
        while j > i + 1 && particle(run[j - 1]) {
            j -= 1;
        }
        if !particle(run[j - 1]) {
            out.push(&run[i..j]);
        }
        i = j;
        while i < run.len() && particle(run[i]) {
            i += 1;
        }
    }
    out
}

fn capitalize(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

/// What the speech model's tokenizer says about a word (ADR 0010, the pieces rule).
#[derive(Debug, PartialEq, Eq)]
enum Spelled {
    /// One or two pieces: the model knows it and writes it right without help.
    Known,
    /// A long word in many (or many short) pieces, or one it can't even spell: jargon.
    Unknown,
    /// Neither, or no pieces to go on.
    Between,
}

fn spelled(word: &str, pieces: &Pieces) -> Spelled {
    if pieces.is_empty() {
        return Spelled::Between;
    }
    let letters = letters(word);
    match pieces.encode(&word.to_lowercase()) {
        None if letters >= UNKNOWN_MIN_LETTERS => Spelled::Unknown,
        None => Spelled::Between,
        Some(ids) if ids.len() <= 2 => Spelled::Known,
        Some(ids) => {
            let n = ids.len();
            let short = n >= 3 && (letters as f32 / n as f32) < UNKNOWN_SHORT_PIECE_LETTERS;
            if letters >= UNKNOWN_MIN_LETTERS && (n >= UNKNOWN_MIN_PIECES || short) {
                Spelled::Unknown
            } else {
                Spelled::Between
            }
        }
    }
}

#[derive(Deserialize)]
struct LlmTerms {
    #[serde(default)]
    terms: Vec<String>,
}

/// Finds the terms in a document with the rules and the language model (see the module
/// notes): ask [`Self::llm_jobs`] until there are none, then take [`Self::result`]. Without a
/// model, [`Self::rules`] is the answer.
pub struct GlossarySearch {
    doc: Doc,
    pieces: Pieces,
    language: SpokenLanguage,
    /// The rules' terms, ranked (not cut).
    rules: Vec<Ranked>,
    /// Per block not yet answered: its lines.
    blocks: HashMap<u64, Vec<String>>,
    pending: Vec<u64>,
    next_block: u64,
    kept: Vec<Ranked>,
    verdicts: Vec<TermVerdict>,
}

impl GlossarySearch {
    /// Runs the rules on `text`, and cuts it into blocks for the language model. `pieces` are
    /// the speech model's token pieces; `language` the document's language (the word sets and
    /// the model's instructions).
    pub fn new(text: &str, pieces: Pieces, language: SpokenLanguage) -> Self {
        let doc = Doc::new(text, language);
        let mut rules = doc.rules(&pieces, language);
        rank(&mut rules);
        let mut s = GlossarySearch {
            doc,
            pieces,
            language,
            rules,
            blocks: HashMap::new(),
            pending: Vec::new(),
            next_block: 0,
            kept: Vec::new(),
            verdicts: Vec::new(),
        };
        // Blocks of whole lines; a line longer than a block is cut between words.
        let mut block: Vec<String> = Vec::new();
        let mut n = 0;
        let lines: Vec<String> = s
            .doc
            .lines
            .iter()
            .map(|l| s.doc.flat[l.start..l.end].replace(LEFT_OUT, "…"))
            .collect();
        for line in &lines {
            let words: Vec<&str> = line.split(' ').collect();
            for chunk in words.chunks(BLOCK_WORDS) {
                if n + chunk.len() > BLOCK_WORDS && !block.is_empty() {
                    s.add_block(std::mem::take(&mut block));
                    n = 0;
                }
                n += chunk.len();
                block.push(chunk.join(" "));
            }
        }
        if !block.is_empty() {
            s.add_block(block);
        }
        s
    }

    fn add_block(&mut self, lines: Vec<String>) {
        let id = self.next_block;
        self.next_block += 1;
        self.blocks.insert(id, lines);
        self.pending.push(id);
    }

    /// The rules' terms, ranked and cut at [`MAX_DOCUMENT_TERMS`]: the same as
    /// [`terms_from_text`].
    pub fn rules(&self) -> Vec<FoundTerm> {
        self.rules
            .iter()
            .take(MAX_DOCUMENT_TERMS)
            .map(|r| r.term.clone())
            .collect()
    }

    /// The blocks still to be run by the language model.
    pub fn llm_jobs(&self) -> Vec<LlmJob> {
        self.pending
            .iter()
            .map(|&id| LlmJob {
                job_id: id,
                instructions: language::glossary_instructions(self.language).to_string(),
                prompt: language::glossary_prompt(self.language, &self.blocks[&id].join("\n")),
                language: self.language,
                kind: LlmTask::Terms,
            })
            .collect()
    }

    /// The language model's answer to a block: JSON in the shape of [`GLOSSARY_SCHEMA`]
    /// (other fields are ignored); a block too long is asked again in halves; a failed one is
    /// skipped.
    pub fn submit_llm(&mut self, job_id: u64, answer: LlmAnswer) {
        let Some(i) = self.pending.iter().position(|&id| id == job_id) else {
            return;
        };
        self.pending.remove(i);
        let Some(block) = self.blocks.remove(&job_id) else {
            return;
        };
        match answer {
            LlmAnswer::Failed => {}
            LlmAnswer::TooLong => {
                if let Some((a, b)) = halves(&block) {
                    self.add_block(a);
                    self.add_block(b);
                }
            }
            LlmAnswer::Json { json } => {
                let Ok(answer) = serde_json::from_str::<LlmTerms>(&json) else {
                    return;
                };
                for term in answer.terms {
                    let verdict = self.check(&term);
                    self.verdicts.push(TermVerdict {
                        text: term.trim().to_string(),
                        verdict: verdict.to_string(),
                    });
                }
            }
        }
    }

    /// Checks a word the model gave, and keeps it if it passes.
    fn check(&mut self, term: &str) -> &'static str {
        let mut term = term.trim().trim_matches(|c: char| {
            matches!(
                c,
                '"' | '“'
                    | '”'
                    | '„'
                    | '«'
                    | '»'
                    | '('
                    | ')'
                    | '['
                    | ']'
                    | ','
                    | ';'
                    | ':'
                    | '!'
                    | '?'
            )
        });
        // A full stop after the term, but not the last of an abbreviation ("m.e.r.").
        if let Some(bare) = term.strip_suffix('.') {
            if !bare.rsplit(' ').next().unwrap_or("").contains('.') {
                term = bare;
            }
        }
        let mut words: Vec<&str> = term.split_whitespace().collect();
        if words.is_empty() {
            return "empty";
        }
        // Words around the name ("de Commissie m.e.r.", "bewonersavond Schonauwen").
        while words.len() > 1 && words[0].starts_with(char::is_lowercase) {
            words.remove(0);
        }
        if words.len() > MAX_TERM_WORDS {
            return "too many words";
        }
        // A sign on its own ("Ernst & Young") is no number.
        if words
            .iter()
            .any(|w| w.contains(|c: char| c.is_ascii_digit()) && number_like(core_of(w)))
        {
            return "has a number";
        }
        let text = words.join(" ");
        let at = self.doc.occurrences(&text);
        if at.is_empty() {
            return "not in the text";
        }
        if let [word] = words.as_slice() {
            let core = core_of(word);
            if language::common(self.language).contains(&core.to_lowercase().as_str()) {
                return "too common";
            }
            // "Booking.com" can be a name, by its capital inside a sentence.
            if is_domain(core) && !self.doc.cap_inside.contains(core) {
                return "a link";
            }
            if spelled(core, &self.pieces) == Spelled::Known && !self.doc.cap_inside.contains(core)
            {
                return "known word";
            }
        }
        if self.rules.iter().any(|r| r.term.text == text) {
            return "found by the rules";
        }
        if self.kept.iter().any(|r| r.term.text == text) {
            return "already found";
        }
        self.kept.push(Ranked {
            term: FoundTerm {
                text,
                count: at.len() as u32,
                reason: TermReason::Model,
                heading: at.iter().any(|&a| self.doc.heading_at(a)),
            },
            first: at[0],
        });
        "kept"
    }

    /// The rules' terms and the model's kept ones, ranked and cut at [`MAX_DOCUMENT_TERMS`].
    pub fn result(&self) -> Vec<FoundTerm> {
        let mut all: Vec<Ranked> = self.rules.iter().chain(&self.kept).cloned().collect();
        rank(&mut all);
        all.truncate(MAX_DOCUMENT_TERMS);
        all.into_iter().map(|r| r.term).collect()
    }

    /// What became of every word the model gave.
    pub fn verdicts(&self) -> Vec<TermVerdict> {
        self.verdicts.clone()
    }
}

/// A block cut in two, at the line break nearest the middle (or between words, when there is
/// none near it); `None` if it is too short to cut.
fn halves(block: &[String]) -> Option<(Vec<String>, Vec<String>)> {
    let counts: Vec<usize> = block.iter().map(|l| l.split(' ').count()).collect();
    let total: usize = counts.iter().sum();
    if total < 2 * MIN_BLOCK_WORDS {
        return None;
    }
    let half = total / 2;
    let mut best: Option<(usize, usize)> = None;
    let mut before = 0;
    for k in 1..block.len() {
        before += counts[k - 1];
        let d = before.abs_diff(half);
        if best.is_none_or(|(_, bd)| d < bd) {
            best = Some((k, d));
        }
    }
    if let Some((k, d)) = best {
        if d <= total / 4 {
            return Some((block[..k].to_vec(), block[k..].to_vec()));
        }
    }
    // Between words, in the line that holds the middle.
    let mut a = Vec::new();
    let mut b = Vec::new();
    let mut seen = 0;
    for (line, &n) in block.iter().zip(&counts) {
        if seen + n <= half {
            a.push(line.clone());
        } else if seen >= half {
            b.push(line.clone());
        } else {
            let words: Vec<&str> = line.split(' ').collect();
            a.push(words[..half - seen].join(" "));
            b.push(words[half - seen..].join(" "));
        }
        seen += n;
    }
    Some((a, b))
}

#[cfg(test)]
mod tests {
    use super::*;

    const NL: SpokenLanguage = SpokenLanguage::Nl;

    /// A space on its own, letters, digits and a little punctuation, plus whole-word pieces
    /// (with the merges that reach them) for a few words, so those are "known".
    fn pieces() -> Pieces {
        pieces_with(&[])
    }

    /// [`pieces`], and `extra` whole-word pieces.
    fn pieces_with(extra: &[&str]) -> Pieces {
        let mut list: Vec<String> = vec!["<unk>".into(), " ".into()];
        list.extend(
            ('a'..='z')
                .chain('A'..='Z')
                .chain('0'..='9')
                .map(String::from),
        );
        list.extend(["-", ".", "'", "&"].map(String::from));
        for word in [
            " vergadering",
            " agenda",
            " gemeente",
            " de",
            " het",
            " planning",
        ]
        .iter()
        .chain(extra)
        {
            for end in 2..=word.len() {
                let piece = word[..end].to_string();
                if !list.contains(&piece) {
                    list.push(piece);
                }
            }
        }
        Pieces::new(&list)
    }

    const AGENDA: &str = "\
Agenda stuurgroep Zuidrand
Datum: 12-03-2025, 14:00 uur
Locatie: Stadskantoor Houten, zaal 2.14
Kenmerk: 2024-117

Aanwezig: Marieke van der Steen (voorzitter), Jan Bakker, Fatima el Amrani, Pieter de Wit, Sanne Jansen
Afgemeld: Kees Verhoeven

1. Opening en mededelingen
Van harte welkom.
2. Verslag van de vorige vergadering
Het verslag van Mei komt later.
3. Planning
Marieke van der Steen licht de planning toe.
Daarna zegt Van der Steen dat de AERIUS-berekening bijna klaar is.
De stikstofdepositie wordt opnieuw berekend door het RIVM.
4. Aansluiting Houten-Noord
Rijkswaterstaat werkt aan het Tracébesluit voor de A27. De aanvraag bij Rijkswaterstaat volgt in het Q3-plan.
Het Waterschap Hoogheemraadschap De Stichtse Rijnlanden wil eerst de effecten op het water zien.
5. Omgevingswet
De omgevingsplanactiviteit en de bruidsschat vragen extra aandacht van de gemeente.
De DSO-koppeling en de Omgevingswet-API zijn getest met FluidAudio.
Een beroep bij de Raad van State is niet uitgesloten.
6. Financiën
De SPUK-aanvraag van €1.200 is ingediend. De KPI voor de WOZ blijft gelijk.
Fatima el Amrani vraagt naar de kosten: 12,5% hoger dan begroot.
7. Bewonersavond
Schonauwen
De bewonersavond in Schonauwen is op 4 mei.
Opgeven via jan@example.nl of https://example.nl/aanmelden.
De Commissie m.e.r. geeft advies over de planning.
8. Rondvraag
9. Sluiting
";

    fn agenda() -> Vec<FoundTerm> {
        terms_from_text(AGENDA, &pieces(), NL)
    }

    fn find<'a>(terms: &'a [FoundTerm], text: &str) -> Option<&'a FoundTerm> {
        terms.iter().find(|t| t.text == text)
    }

    fn has(terms: &[FoundTerm], text: &str) -> bool {
        find(terms, text).is_some()
    }

    #[test]
    fn the_fixture_knows_some_words() {
        let p = pieces();
        assert_eq!(p.encode("vergadering").map(|v| v.len()), Some(1));
        assert!(p.encode("omgevingsplanactiviteit").unwrap().len() >= 4);
        assert_eq!(spelled("vergadering", &p), Spelled::Known);
        assert_eq!(spelled("omgevingsplanactiviteit", &p), Spelled::Unknown);
    }

    #[test]
    fn the_pieces_rule() {
        let make = |pieces: &[&str]| {
            Pieces::new(&pieces.iter().map(|p| p.to_string()).collect::<Vec<_>>())
        };
        let letters = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k"];
        // 8 letters in 3 short pieces.
        let mut list = vec![" "];
        list.extend(letters);
        list.extend([" a", " ab", " abc", "de", "def", "gh"]);
        let p = make(&list);
        assert_eq!(p.encode("abcdefgh").map(|v| v.len()), Some(3));
        assert_eq!(spelled("abcdefgh", &p), Spelled::Unknown);
        // 11 letters in 3 pieces of 3.7 letters on average.
        let mut list = vec![" "];
        list.extend(letters);
        list.extend([
            " a", " ab", " abc", " abcd", "ef", "efg", "efgh", "ij", "ijk",
        ]);
        let p = make(&list);
        assert_eq!(p.encode("abcdefghijk").map(|v| v.len()), Some(3));
        assert_eq!(spelled("abcdefghijk", &p), Spelled::Between);
        // No pieces: the rule is off.
        assert_eq!(spelled("abcdefgh", &Pieces::default()), Spelled::Between);
    }

    #[test]
    fn names_inside_sentences_are_found() {
        let terms = agenda();
        for name in ["Tracébesluit", "Commissie", "Rijnlanden", "Zuidrand"] {
            assert_eq!(
                find(&terms, name).map(|t| t.reason),
                Some(TermReason::Name),
                "{name}"
            );
        }
        // At a sentence start, but capitalized inside one elsewhere.
        let r = find(&terms, "Rijkswaterstaat").unwrap();
        assert_eq!((r.count, r.reason), (2, TermReason::Name));
    }

    #[test]
    fn a_capital_at_the_start_of_a_line_needs_more() {
        let terms = agenda();
        for word in [
            "Planning", "Datum", "Locatie", "Kenmerk", "Daarna", "Opgeven",
        ] {
            assert!(!has(&terms, word), "{word}");
        }
        let s = find(&terms, "Schonauwen").unwrap();
        assert_eq!((s.count, s.reason, s.heading), (2, TermReason::Name, true));
        // Known by the pieces and nowhere else capitalized: at a line start, not taken.
        let terms = terms_from_text("Planning\nWe maken een planning.", &pieces(), NL);
        assert!(terms.is_empty(), "{terms:?}");
    }

    #[test]
    fn names_with_particles_are_one_term() {
        let terms = agenda();
        for name in [
            "Marieke van der Steen",
            "Raad van State",
            "Fatima el Amrani",
            "Pieter de Wit",
            "Jan Bakker",
            "Kees Verhoeven",
            "Stadskantoor Houten",
        ] {
            assert_eq!(
                find(&terms, name).map(|t| t.reason),
                Some(TermReason::Names),
                "{name}"
            );
        }
        assert_eq!(find(&terms, "Marieke van der Steen").unwrap().count, 2);
        assert_eq!(find(&terms, "Fatima el Amrani").unwrap().count, 2);
        // A particle at a sentence start goes; inside a sentence it stays.
        let terms = terms_from_text(
            "De Vries zegt het.\nWe vragen het aan De Vries.",
            &Pieces::default(),
            NL,
        );
        assert!(has(&terms, "Vries"));
        assert!(has(&terms, "De Vries"));
        // A particle that starts no name goes at a sentence start, with the ones after it.
        let text = "In de Raad van State is het stil.\nOp de A27 staat file.\nHet Waterschap Rivierenland komt.\nWe gaan naar Bergen op Zoom.";
        let terms = terms_from_text(text, &Pieces::default(), NL);
        let texts: Vec<&str> = terms.iter().map(|t| t.text.as_str()).collect();
        assert_eq!(
            texts,
            [
                "Raad van State",
                "Waterschap Rivierenland",
                "Bergen op Zoom",
                "Van State",
                "A27"
            ]
        );
        // Inside a sentence a capitalized one stays ("Het Utrechts Archief").
        let terms = terms_from_text("Zie bij Het Utrechts Archief.", &Pieces::default(), NL);
        assert!(has(&terms, "Het Utrechts Archief"), "{terms:?}");
    }

    #[test]
    fn a_surname_with_its_particle_is_found_alone_too() {
        let terms = agenda();
        // From the full name twice, and on its own once.
        let s = find(&terms, "Van der Steen").unwrap();
        assert_eq!((s.count, s.reason), (3, TermReason::Names));
        assert_eq!(
            find(&terms, "El Amrani").map(|t| (t.count, t.reason)),
            Some((2, TermReason::SurnameAlone))
        );
        assert_eq!(
            find(&terms, "De Wit").map(|t| t.reason),
            Some(TermReason::SurnameAlone)
        );
    }

    #[test]
    fn runs_longer_than_four_words_are_cut() {
        let terms = agenda();
        assert!(terms.iter().all(|t| t.text.split(' ').count() <= 4));
        assert!(has(&terms, "Waterschap Hoogheemraadschap De Stichtse"));
        assert!(has(&terms, "Rijnlanden"));
        assert!(!has(
            &terms,
            "Waterschap Hoogheemraadschap De Stichtse Rijnlanden"
        ));
        // Pieces neither end nor begin with a particle.
        let run = [0, 1, 2, 3, 4, 5, 6];
        let particle = |j: usize| j == 3 || j == 4;
        assert_eq!(cut(&run, particle), vec![&[0, 1, 2][..], &[5, 6][..]]);
    }

    #[test]
    fn abbreviations_and_shapes_are_found() {
        let terms = agenda();
        for (text, reason) in [
            ("KPI", TermReason::Abbreviation),
            ("WOZ", TermReason::Abbreviation),
            ("RIVM", TermReason::Abbreviation),
            ("A27", TermReason::Abbreviation),
            ("Q3-plan", TermReason::Shape),
            ("AERIUS-berekening", TermReason::Shape),
            ("SPUK-aanvraag", TermReason::Shape),
            ("DSO-koppeling", TermReason::Shape),
            ("Omgevingswet-API", TermReason::Shape),
            ("FluidAudio", TermReason::Shape),
            ("Houten-Noord", TermReason::Shape),
        ] {
            assert_eq!(find(&terms, text).map(|t| t.reason), Some(reason), "{text}");
        }
        // Also inside a name.
        assert!(has(&terms, "Aansluiting Houten-Noord"));
        let terms = terms_from_text("Volgens het EU en de iPhone-app.", &Pieces::default(), NL);
        assert!(has(&terms, "EU") && has(&terms, "iPhone-app"), "{terms:?}");
    }

    #[test]
    fn numbers_dates_links_and_addresses_are_left_out() {
        let terms = agenda();
        for t in &terms {
            for bad in [
                "2024", "117", "12-03", "1.200", "12,5", "2.14", "@", "://", "example",
            ] {
                assert!(!t.text.contains(bad), "{t:?}");
            }
            assert!(
                !["Van", "De", "Mei", "Het", "Een", "Agenda"].contains(&t.text.as_str()),
                "{t:?}"
            );
        }
        let terms = terms_from_text(
            "Zie www.Example.nl en stuk BW/2024/117 van de 12e, om 14u30.",
            &Pieces::default(),
            NL,
        );
        assert!(terms.is_empty(), "{terms:?}");
    }

    /// The rules' words, in the order of the text.
    fn words_in(text: &str, language: SpokenLanguage) -> Vec<String> {
        let mut terms = Doc::new(text, language).rules(&Pieces::default(), language);
        terms.sort_by_key(|r| r.first);
        terms.into_iter().map(|r| r.term.text).collect()
    }

    /// What becomes of each word the model gives for `text`.
    fn verdicts(text: &str, language: SpokenLanguage, terms: &[&str]) -> Vec<String> {
        let mut s = GlossarySearch::new(text, Pieces::default(), language);
        s.submit_llm(0, json(terms));
        s.verdicts().into_iter().map(|v| v.verdict).collect()
    }

    #[test]
    fn links_are_left_out() {
        let en = SpokenLanguage::En;
        for link in [
            "https://example.nl/Aanmelden?utm_source=Nieuwsbrief&id=1234#Kop",
            "HTTPS://Example.nl/Aanmelden",
            "http://localhost:8080/Beheer/KPI",
            "www.Example.nl/Aanmelden",
            "WWW.EXAMPLE.NL/PAD",
            "example.nl/Pad/Nieuwsbrief",
            "Example.nl/Pad",
            "EXAMPLE.NL/PAD/KPI",
            "mijn.example.co.uk/Pad?id=A27",
            "example.nl:8080/Pad",
            "example.nl?Page=A27",
            "example.nl#Nieuwsbrief",
            "example.nl",
            "example.be",
            "bit.ly/3AbCdEf",
            "utm_source=Nieuwsbrief",
            "page=1234",
            "?ID=A27&Bron=Nieuwsbrief",
            "Jan.Bakker@Example.nl",
            "mailto:Jan@example.nl?subject=Nieuwsbrief",
        ] {
            for (before, after) in [
                ("", ""),
                ("(", ")"),
                ("<", ">,"),
                ("\u{201c}", "\u{201d}."),
                ("[", "];"),
                ("", "!"),
            ] {
                let text = format!("We zien {before}{link}{after} en Bunnik daar.");
                assert_eq!(words_in(&text, NL), ["Bunnik"], "{text}");
                let text = format!("They met {before}{link}{after} and Bunnik there.");
                assert_eq!(words_in(&text, en), ["Bunnik"], "{text}");
            }
        }
        // The words of a link in Markdown or HTML are text.
        let text = "Zie de [Nieuwsbrief](https://example.nl/KPI) en <https://example.nl/a>Bunnik.";
        assert_eq!(words_in(text, NL), ["Nieuwsbrief", "Bunnik"]);
        // At the start of a line the capital says little: a domain, not a name.
        let terms = terms_from_text("Omgevingsloket.nl\nVragen", &pieces(), NL);
        assert!(terms.is_empty(), "{terms:?}");
    }

    #[test]
    fn a_link_over_two_lines_is_left_out() {
        let en = SpokenLanguage::En;
        // Cut in the middle, or the second line has a word only a link has.
        for (first, second) in [
            ("https://example.nl/Aanmelden?utm_source=", "Nieuwsbrief"),
            ("https://example.nl/a?id=1&", "Bron=Nieuwsbrief"),
            ("https://example.nl/a?utm_", "campaign=Voorjaar"),
            ("https://example.nl/bewoners-", "Avond"),
            ("example.nl/bewoners-", "Avond/KPI"),
            ("https://example.nl/a%20", "Avond%20Bunnik"),
            ("https://example.nl/Aan", "Melden?id=1234"),
            ("https://example.nl/Aan", "melden_Voorjaar"),
            ("https://example.nl", "/Aanmelden/KPI"),
            ("https://example.nl/", "Nieuwsbrief-maart-2024"),
            ("https://example.nl/", "nieuws/KPI/Voorjaar"),
            ("https://example.nl/", "Meld-u-aan-voor"),
            ("https://example.nl/bewoners-sch", "auwen-2024-voorjaar-A27"),
            ("https://example.nl/nieu", "ws/Voorjaar/KPI"),
        ] {
            for end in ["\n", "\r\n", "\u{2028}"] {
                let text = format!("Kijk op {first}{end}{second}, zegt Bunnik.");
                assert_eq!(words_in(&text, NL), ["Bunnik"], "{text}");
                let text = format!("Look at {first}{end}{second}, says Bunnik.");
                assert_eq!(words_in(&text, en), ["Bunnik"], "{text}");
            }
        }
        // Over three lines.
        let text = "Zie https://example.nl/a?x=\nVoorjaar-\nNieuwsbrief en Bunnik.";
        assert_eq!(words_in(text, NL), ["Bunnik"]);
        assert_eq!(
            verdicts(text, NL, &["Voorjaar", "Nieuwsbrief"]),
            ["not in the text"; 2]
        );
    }

    #[test]
    fn text_after_a_whole_link_stays() {
        for link in [
            "https://example.nl/",
            "https://example.nl/aanmelden",
            "https://example.nl/a?id=1234",
            "https://example.nl/aanmelden.",
            "www.example.nl",
            "example.nl/pad",
            "https://example.nl/bewoners-.",
        ] {
            for next in [
                "Rijkswaterstaat",
                "Houten/Utrecht",
                "Houten-Noord",
                "Bergen-op-Zoom",
                "R&D",
                "A2/A27",
                "Q3-plan",
                "covid-19-aanpak",
            ] {
                let text = format!("Dat staat op {link}\n{next} komt.");
                let without = words_in(&format!("Dat staat daar.\n{next} komt."), NL);
                assert_eq!(words_in(&text, NL), without, "{text}");
                let first = next.split('/').next().unwrap();
                let verdict = verdicts(&text, NL, &[first]);
                assert_ne!(verdict, ["not in the text"], "{text}");
            }
        }
        let text = "Dat staat op https://example.nl/pad\nAnna-Maria-van-Dam komt.";
        assert_eq!(
            verdicts(text, NL, &["Anna-Maria-van-Dam"]),
            ["found by the rules"]
        );
        // Not over an empty line, nor into a list.
        for text in [
            "Zie https://example.nl/a?x=\n\nWe zien Bunnik.",
            "Zie https://example.nl/a?x=\r\n\r\nBunnik en Bunnik.",
            "Zie https://example.nl/a-\n- Overleg met Bunnik",
            "Zie https://example.nl/a-\n3. Overleg met Bunnik",
        ] {
            assert_eq!(words_in(text, NL), ["Bunnik"], "{text:?}");
        }
        assert_eq!(
            verdicts("Zie https://example.nl/a-\n\nBunnik komt.", NL, &["Bunnik"]),
            ["kept"]
        );
    }

    #[test]
    fn file_names_are_left_out() {
        let en = SpokenLanguage::En;
        for name in [
            "Notulen_2024-03.docx",
            "bijlage2.pdf",
            "Bijlage-A27.PDF",
            "NOTULEN.DOCX",
            "Notulen.Docx",
            "Begroting.xlsx",
            "Foto\u{2019}s.zip",
            "Presentatie.key",
            "Plan.DOC",
            "Scan1.jpeg",
            "Notulen.docx.pdf",
            "Notulen(1).docx",
            "Notulen.docx-Bestand",
            "Stukken/Houten/Notulen.docx",
            "C:\\Stukken\\Notulen.docx",
            "/Users/Jan/Notulen.docx",
        ] {
            for (before, after) in [
                ("", ""),
                ("(", ")"),
                ("\u{201c}", "\u{201d},"),
                ("'", "'."),
                ("bijlage:", ";"),
            ] {
                let text = format!("Ook zien we {before}{name}{after} en Bunnik daar.");
                assert_eq!(words_in(&text, NL), ["Bunnik"], "{text}");
                let text = format!("There is {before}{name}{after} and Bunnik there.");
                assert_eq!(words_in(&text, en), ["Bunnik"], "{text}");
            }
        }
        assert!(words_in("Bijlagen Agenda.pdf,Begroting.xlsx", NL).is_empty());
    }

    #[test]
    fn file_names_with_spaces_are_left_out() {
        let en = SpokenLanguage::En;
        for (text, found) in [
            ("Zie ook Nota maart 2024.docx van Bunnik.", vec!["Bunnik"]),
            ("Zie ook Nota (def).docx van Bunnik.", vec!["Bunnik"]),
            (
                "Bijlagen: Nota maart 2024.docx, Begroting Bunnik 2025 def.xlsx en Plan.pdf",
                vec![],
            ),
            (
                "Zo zegt Kees (Advies Raad van State.pdf) ook.",
                vec!["Kees"],
            ),
            (
                "Lees \u{201c}Advies aan de Raad over KPI.pdf\u{201d} van Kees.",
                vec!["Kees"],
            ),
            // The word before it may be somebody's name.
            (
                "Morgen stuurt Marieke Begroting 2024.xlsx rond.",
                vec!["Marieke"],
            ),
            (
                "Morgen stuurt Jan Bakker Begroting.xlsx rond.",
                vec!["Jan Bakker"],
            ),
            ("Aan Jan Bakker: Begroting 2024.xlsx", vec!["Jan Bakker"]),
            ("Ook mailt Jan notulen_2024.docx rond.", vec!["Jan"]),
            ("Ook mailt Jan nota versie 2.docx rond.", vec!["Jan"]),
            ("Voor Jan: hij mailt Kees 2 of 3.pdf", vec!["Jan", "Kees"]),
            (
                "Stukken: Nota.docx van Kees Bakker en Begroting.xlsx",
                vec!["Kees Bakker"],
            ),
            // A line of its own, as in a list of attachments.
            (
                "Stukken\nNota Raad van State.pdf\n- Begroting Gemeente Houten.xlsx\n\
                 2. Kaart Zuidrand.png;\n•Plan Bunnik.pdf",
                vec![],
            ),
            (
                "Hier heeft Marieke de Begroting Houten.xlsx",
                vec!["Marieke de Begroting", "De Begroting"],
            ),
            // Capitalized months and versions.
            ("Zie ook Nota Mei 2024.docx van Bunnik.", vec!["Bunnik"]),
            (
                "Zie ook Nota 2024 Definitief.docx van Bunnik.",
                vec!["Bunnik"],
            ),
            ("Zie ook Nota Versie 2.docx van Bunnik.", vec!["Bunnik"]),
            ("Ook stuurt Marieke Concept.docx rond.", vec!["Marieke"]),
            // A path with spaces.
            (
                "Zie ook /Users/Jan/Mijn Documenten/Nota.docx van Bunnik.",
                vec!["Bunnik"],
            ),
            (
                "Zie ook C:\\Stukken\\Raad Houten\\Nota.docx van Bunnik.",
                vec!["Bunnik"],
            ),
        ] {
            assert_eq!(words_in(text, NL), found, "{text}");
        }
        for (text, found) in [
            (
                "We read Minutes March 2024.docx from Bunnik.",
                vec!["Bunnik"],
            ),
            (
                "Attached: Bank of England.pdf, Budget Bunnik 2025 final.xlsx",
                vec![],
            ),
            ("We asked Alice Budget 2024.xlsx today.", vec!["Alice"]),
            (
                "We read Budget March 2024.docx from Bunnik.",
                vec!["Bunnik"],
            ),
            (
                "We read Budget 2024 Final.xlsx from Bunnik.",
                vec!["Bunnik"],
            ),
            ("We read Budget 5 March.docx from Bunnik.", vec!["Bunnik"]),
            ("Attached\nReport Bank of England.pdf", vec![]),
        ] {
            assert_eq!(words_in(text, en), found, "{text}");
        }
    }

    /// Data without spaces (a table on one line): looking for links in it one by one took
    /// minutes for a megabyte, and it is no text anyway.
    #[test]
    fn a_very_long_word_is_left_out() {
        let data = "Jan@example.nl,Nota.docx,Houten,".repeat(1 << 15);
        assert_eq!(
            words_in(&format!("We zien {data} en Bunnik daar."), NL),
            ["Bunnik"]
        );
        let link = format!("https://example.nl/Pad?id={}", "A27/".repeat(1000));
        assert_eq!(words_in(&format!("Zie {link}\nBunnik."), NL).len(), 0);
        assert_eq!(
            verdicts(&format!("Zie {link}\nBunnik."), NL, &["Bunnik", "A27"]),
            ["kept", "not in the text"]
        );
    }

    #[test]
    fn words_with_a_full_stop_or_slash_are_no_links_or_files() {
        for (text, found) in [
            (
                "Over Houten/Utrecht en A2/A27.",
                vec!["Houten", "Utrecht", "A2", "A27"],
            ),
            ("Stuk BW/2024/117 over R&D.", vec!["R&D"]),
            (
                "We bouwen met Node.js en Vue.js.",
                vec!["Node.js", "Vue.js"],
            ),
            ("We bouwen met Node.js/React.", vec!["Node.js", "React"]),
            ("We kiezen Booking.com weer.", vec!["Booking.com"]),
            ("Met J.P. Balkenende en Kees a.u.b.", vec!["Kees"]),
            (
                "Dat is klaar.De A27 wacht a.u.b. op Bunnik.",
                vec!["klaar.De A27", "klaar.De", "A27", "Bunnik"],
            ),
            (
                "Over Bunnik.Pages en Zuidrand.De",
                vec!["Bunnik.Pages", "Zuidrand.De"],
            ),
            ("Vraag het aan @Bunnik en Kees.", vec!["Kees"]),
        ] {
            assert_eq!(words_in(text, NL), found, "{text}");
        }
        // The model may still give the words around such a full stop.
        for (text, term) in [
            ("De stikstofdepositie.de volgende stap", "stikstofdepositie"),
            ("De bruidsschat is klaar.nu verder", "klaar"),
            (
                "Kosten van Bouwbedrijf Jansen B.V. zijn",
                "Bouwbedrijf Jansen B.V.",
            ),
            ("We bouwen in ASP.NET/C# verder", "ASP.NET"),
            ("De heer J.P. Balkenende komt", "J.P. Balkenende"),
        ] {
            assert_eq!(verdicts(text, NL, &[term]), ["kept"], "{text}");
        }
    }

    #[test]
    fn model_terms_from_links_and_file_names_are_refused() {
        let text = "Schrijf je in voor de nieuwsbrief Voorjaar.\n\
            Kijk op https://example.nl/Aanmelden?utm_source=Nieuwsbrief&id=A27 of example.nl/pad.\n\
            Lees Notulen_2024-03.docx en bijlage2.pdf van de Zuidrand, of mail info@voorbeeld.nl.\n\
            Omgevingsloket.nl en voorbeeld.de";
        let refused = [
            "https://example.nl/Aanmelden?utm_source=Nieuwsbrief&id=A27",
            "Aanmelden",
            "Nieuwsbrief",
            "utm_source=Nieuwsbrief",
            "utm_source",
            "A27",
            "example.nl/pad",
            "example.nl",
            "example",
            "pad",
            "Notulen_2024-03.docx",
            "Notulen",
            "bijlage2.pdf",
            "bijlage2",
            "docx",
            "voorbeeld.nl",
        ];
        let got = verdicts(text, NL, &refused);
        for (term, verdict) in refused.iter().zip(&got) {
            assert_eq!(verdict, "not in the text", "{term}");
        }
        assert_eq!(
            verdicts(text, NL, &["Omgevingsloket.nl", "voorbeeld.de"]),
            ["a link"; 2]
        );
        // In a link or file name, and in the text too: only the text counts.
        let text =
            "Lees Zuidrand.docx op https://example.nl/Zuidrand\nOver de Zuidrand en Voorjaar.";
        let mut s = GlossarySearch::new(text, Pieces::default(), NL);
        assert_eq!(find(&s.rules(), "Zuidrand").map(|t| t.count), Some(1));
        assert_eq!(
            s.llm_jobs()[0].prompt,
            "Tekst:\nLees … op …\nOver de Zuidrand en Voorjaar."
        );
        s.submit_llm(0, json(&["de Zuidrand en Voorjaar"]));
        let kept = find(&s.result(), "Zuidrand en Voorjaar").cloned().unwrap();
        assert_eq!((kept.count, kept.heading), (1, false));
        // In English.
        let text = "Sign up at example.com/Newsletter or read Minutes_2024.docx.\nThe Newsletter is monthly.";
        let mut s = GlossarySearch::new(text, Pieces::default(), SpokenLanguage::En);
        s.submit_llm(0, json(&["Newsletter", "Minutes_2024", "example.com"]));
        let got: Vec<String> = s.verdicts().into_iter().map(|v| v.verdict).collect();
        assert_eq!(got[0], "found by the rules");
        assert_eq!(got[2], "not in the text");
        assert_ne!(got[1], "kept");
        assert_eq!(find(&s.result(), "Newsletter").map(|t| t.count), Some(1));
    }

    #[test]
    fn words_the_model_knows_are_left_out_unless_names() {
        let text = "De kosten voor de gemeente stijgen.\nDat zegt de Gemeente zelf.";
        let terms = terms_from_text(text, &pieces(), NL);
        assert_eq!(terms.len(), 1, "{terms:?}");
        assert_eq!(
            (terms[0].text.as_str(), terms[0].reason),
            ("Gemeente", TermReason::Name)
        );
    }

    #[test]
    fn long_words_in_many_pieces_are_jargon() {
        let terms = agenda();
        for word in [
            "omgevingsplanactiviteit",
            "bruidsschat",
            "stikstofdepositie",
        ] {
            assert_eq!(
                find(&terms, word).map(|t| t.reason),
                Some(TermReason::Unknown),
                "{word}"
            );
        }
        assert!(!has(&terms, "vergadering") && !has(&terms, "gemeente"));
        // Without pieces the rule is off.
        let terms = terms_from_text(AGENDA, &Pieces::default(), NL);
        assert!(!has(&terms, "omgevingsplanactiviteit"));
    }

    #[test]
    fn terms_are_ranked_and_capped() {
        let terms = agenda();
        let tiers: Vec<u8> = terms.iter().map(|t| t.reason.tier()).collect();
        assert!(tiers.windows(2).all(|w| w[0] <= w[1]), "{terms:?}");
        // Once more in the list of those present: "Van der Steen" before the full name.
        let at = |text: &str| terms.iter().position(|t| t.text == text).unwrap();
        assert!(at("Van der Steen") < at("Marieke van der Steen"));
        // The heading bonus: once in a heading beats twice in a sentence.
        let text = "Daarna spraken we met Bunnik en nog eens met Bunnik over de weg.\nOverleg met Zuidrand";
        let terms = terms_from_text(text, &Pieces::default(), NL);
        let texts: Vec<&str> = terms.iter().map(|t| t.text.as_str()).collect();
        assert_eq!(texts, ["Zuidrand", "Bunnik"]);
        // Without it, the order of occurrence decides a tie.
        let text = "We zagen Bunnik.\nToen zagen we Zuidrand.";
        let terms = terms_from_text(text, &Pieces::default(), NL);
        let texts: Vec<&str> = terms.iter().map(|t| t.text.as_str()).collect();
        assert_eq!(texts, ["Bunnik", "Zuidrand"]);

        let letter = |n: usize| char::from(b'a' + (n % 26) as u8);
        let text: String = (0..400)
            .map(|i| {
                format!(
                    "Toen kwam K{}{}{}.\n",
                    letter(i / 676),
                    letter(i / 26),
                    letter(i)
                )
            })
            .collect();
        let terms = terms_from_text(&text, &Pieces::default(), NL);
        assert_eq!(terms.len(), MAX_DOCUMENT_TERMS);
        assert!(terms.iter().all(|t| t.reason == TermReason::Name));
    }

    #[test]
    fn english_rules_use_english_particles_and_words() {
        let en = SpokenLanguage::En;
        let text = "The Bank of England met the Department for Transport on Monday.\nAgenda\nWe asked Mr Smith.";
        let terms = terms_from_text(text, &Pieces::default(), en);
        assert!(has(&terms, "Bank of England"), "{terms:?}");
        assert!(has(&terms, "Department for Transport"));
        assert!(has(&terms, "Smith"));
        // "of" joins a name but starts no surname.
        assert!(!has(&terms, "Of England") && !has(&terms, "For Transport"));
        for word in ["Monday", "Agenda", "The", "Mr", "Mr Smith"] {
            assert!(!has(&terms, word), "{word}");
        }
        // In Dutch "of" is a common word, not a particle.
        let terms = terms_from_text(text, &Pieces::default(), NL);
        assert!(!has(&terms, "Bank of England"));
    }

    #[test]
    fn names_joined_by_and_are_found_on_their_own() {
        let en = SpokenLanguage::En;
        let texts = |text: &str| -> Vec<String> {
            terms_from_text(text, &Pieces::default(), en)
                .into_iter()
                .map(|t| t.text)
                .collect()
        };
        let terms = texts("Yesterday we met Alice and Bob to discuss the budget.");
        for name in ["Alice", "Bob"] {
            assert!(terms.iter().any(|t| t == name), "{name}: {terms:?}");
        }
        let terms = texts("Present: Alice Smith and Bob Jones.");
        assert!(terms.iter().any(|t| t == "Alice Smith"), "{terms:?}");
        assert!(terms.iter().any(|t| t == "Bob Jones"), "{terms:?}");
        assert!(!terms.iter().any(|t| t.contains(" and ")), "{terms:?}");
        let terms = texts("Present: Alice Smith, Bob Jones and Carol White.");
        for name in ["Alice Smith", "Bob Jones", "Carol White"] {
            assert!(terms.iter().any(|t| t == name), "{name}: {terms:?}");
        }
        assert!(!terms.iter().any(|t| t.contains(" and ")), "{terms:?}");
    }

    #[test]
    fn a_name_after_a_title_is_inside_a_sentence() {
        let en = SpokenLanguage::En;
        let terms = terms_from_text(
            "Mr. Smith and Dr. Jones met Mrs. O'Brien at McDonald's.",
            &Pieces::default(),
            en,
        );
        for name in ["Smith", "Jones", "O'Brien"] {
            assert!(has(&terms, name), "{name}: {terms:?}");
        }
        for title in ["Mr", "Dr", "Mrs"] {
            assert!(!has(&terms, title), "{title}: {terms:?}");
        }
        let text = "Notulen\nAanwezig: dhr. Jansen, mevr. Bakker en Kees de Boer.";
        let terms = terms_from_text(text, &pieces(), NL);
        for name in ["Jansen", "Bakker", "Kees de Boer"] {
            assert!(has(&terms, name), "{name}: {terms:?}");
        }
        for title in ["dhr", "Dhr", "mevr"] {
            assert!(!has(&terms, title), "{title}: {terms:?}");
        }
    }

    #[test]
    fn roads_written_as_a_pair_are_found() {
        let terms = terms_from_text("Over de A2/A27 bij Utrecht-Noord.", &Pieces::default(), NL);
        for road in ["A2", "A27", "Utrecht-Noord"] {
            assert!(has(&terms, road), "{road}: {terms:?}");
        }
        let terms = terms_from_text("Werk aan de A12-A20 en N201/N231.", &Pieces::default(), NL);
        for road in ["A12-A20", "N201", "N231"] {
            assert!(has(&terms, road), "{road}: {terms:?}");
        }
        // Document numbers stay out.
        for number in ["BW/2024/117", "2024-117a", "BW-2024"] {
            assert!(number_like(number), "{number}");
        }
    }

    fn json(terms: &[&str]) -> LlmAnswer {
        LlmAnswer::Json {
            json: serde_json::json!({ "terms": terms, "note": "ignored" }).to_string(),
        }
    }

    #[test]
    fn the_model_is_asked_per_block() {
        let line = ["tekst"; 25].join(" ");
        let text = [line.as_str(); 30].join("\n");
        let s = GlossarySearch::new(&text, pieces(), NL);
        let jobs = s.llm_jobs();
        assert_eq!(jobs.len(), 3);
        for job in &jobs {
            assert_eq!(job.kind, LlmTask::Terms);
            assert_eq!(job.language, NL);
            assert_eq!(job.instructions, language::glossary_instructions(NL));
            let block = job.prompt.strip_prefix("Tekst:\n").unwrap();
            assert!(block.split('\n').all(|l| l == line), "cut at lines");
        }
        let words: Vec<usize> = jobs
            .iter()
            .map(|j| j.prompt.split_whitespace().count() - 1)
            .collect();
        assert_eq!(words, [350, 350, 50]);

        // A line longer than a block is cut between words, and starts a block of its own.
        let text = format!("Kop\n{}", ["woord"; 800].join(" "));
        let s = GlossarySearch::new(&text, pieces(), SpokenLanguage::En);
        let jobs = s.llm_jobs();
        let words: Vec<usize> = jobs
            .iter()
            .map(|j| j.prompt.split_whitespace().count() - 1)
            .collect();
        assert_eq!(words, [1, 350, 350, 100]);
        assert_eq!(jobs[0].prompt, "Text:\nKop");
        assert_eq!(jobs[0].language, SpokenLanguage::En);
        assert_eq!(
            jobs[0].instructions,
            language::glossary_instructions(SpokenLanguage::En)
        );
    }

    #[test]
    fn model_terms_are_checked() {
        let mut s = GlossarySearch::new(AGENDA, pieces(), NL);
        let jobs = s.llm_jobs();
        assert_eq!(jobs.len(), 1);
        let proposals = [
            ("", "empty"),
            ("vergadering", "too common"),
            ("stuk 2024-117", "has a number"),
            ("de Commissie m.e.r.", "kept"),
            ("bewonersavond Schonauwen", "found by the rules"),
            (
                "planning bestemmingsplan naar omgevingsplan",
                "not in the text",
            ),
            (
                "Waterschap Hoogheemraadschap De Stichtse Rijnlanden",
                "too many words",
            ),
            ("gemeente", "known word"),
            ("Planning", "known word"),
            ("Tracébesluit.", "found by the rules"),
            ("Stichtse Rijnlanden", "kept"),
            ("Stichtse Rijnlanden", "already found"),
            ("Provincie Utrecht", "not in the text"),
            // Words on two lines are not one term.
            ("Zuidrand Datum", "not in the text"),
        ];
        let terms: Vec<&str> = proposals.iter().map(|p| p.0).collect();
        s.submit_llm(jobs[0].job_id, json(&terms));
        assert!(s.llm_jobs().is_empty());
        let verdicts = s.verdicts();
        assert_eq!(verdicts.len(), proposals.len());
        for (v, (text, verdict)) in verdicts.iter().zip(proposals) {
            assert_eq!((v.text.as_str(), v.verdict.as_str()), (text, verdict));
        }
    }

    #[test]
    fn model_terms_with_signs_and_capitals_are_checked() {
        let p = pieces_with(&[" eu"]);
        let mut s = GlossarySearch::new("We spraken met Ernst & Young over de EU.", p, NL);
        let proposals = [
            // A sign is no number.
            ("Ernst & Young", "kept"),
            // A word the pieces know, capitalized inside a sentence: not "known word".
            ("EU", "found by the rules"),
            ("\u{201c}Ernst & Young\u{201d}", "already found"),
        ];
        let terms: Vec<&str> = proposals.iter().map(|p| p.0).collect();
        s.submit_llm(0, json(&terms));
        let verdicts: Vec<(String, String)> = s
            .verdicts()
            .into_iter()
            .map(|v| (v.text, v.verdict))
            .collect();
        let expected: Vec<(String, String)> = proposals
            .iter()
            .map(|(t, v)| (t.to_string(), v.to_string()))
            .collect();
        assert_eq!(verdicts, expected);
        assert!(has(&s.result(), "Ernst & Young"));
    }

    #[test]
    fn model_terms_add_to_the_rules() {
        let mut s = GlossarySearch::new(AGENDA, pieces(), NL);
        let rules = s.rules();
        assert_eq!(rules, agenda());
        let job = s.llm_jobs()[0].job_id;
        s.submit_llm(
            job,
            json(&["de Commissie m.e.r.", "Stichtse Rijnlanden", "RIVM"]),
        );
        let result = s.result();
        assert_eq!(result.len(), rules.len() + 2);
        assert!(rules.iter().all(|r| result.contains(r)));
        let m = find(&result, "Commissie m.e.r.").unwrap();
        assert_eq!(
            (m.count, m.reason, m.heading),
            (1, TermReason::Model, false)
        );
        let tiers: Vec<u8> = result.iter().map(|t| t.reason.tier()).collect();
        assert!(tiers.windows(2).all(|w| w[0] <= w[1]));
        // Answers to unknown or answered jobs change nothing.
        s.submit_llm(job, json(&["Bruidsschat"]));
        s.submit_llm(99, LlmAnswer::Failed);
        assert_eq!(s.result(), result);
    }

    #[test]
    fn a_block_too_long_is_asked_again_in_halves() {
        let line = ["tekst"; 10].join(" ");
        let text = [line.as_str(); 20].join("\n");
        let mut s = GlossarySearch::new(&text, pieces(), NL);
        let job = s.llm_jobs()[0].job_id;
        s.submit_llm(job, LlmAnswer::TooLong);
        let jobs = s.llm_jobs();
        assert_eq!(jobs.len(), 2);
        for j in &jobs {
            let block = j.prompt.strip_prefix("Tekst:\n").unwrap();
            assert_eq!(block.split('\n').count(), 10);
            assert!(block.split('\n').all(|l| l == line));
        }
        // 100 words is cut once more; 50 is too short to cut, and is skipped.
        s.submit_llm(jobs[0].job_id, LlmAnswer::TooLong);
        assert_eq!(s.llm_jobs().len(), 3);
        let small = s.llm_jobs().last().unwrap().job_id;
        s.submit_llm(small, LlmAnswer::TooLong);
        assert_eq!(s.llm_jobs().len(), 2);
        for j in s.llm_jobs() {
            s.submit_llm(j.job_id, LlmAnswer::Failed);
        }
        assert!(s.llm_jobs().is_empty());
        assert_eq!(s.result(), s.rules());

        // One long line is cut between words.
        let block = [["woord"; 200].join(" ")];
        let (a, b) = halves(&block).unwrap();
        assert_eq!((a.len(), b.len()), (1, 1));
        assert_eq!(
            (a[0].split(' ').count(), b[0].split(' ').count()),
            (100, 100)
        );
        // A line break far from the middle is not used.
        let block = ["kop".to_string(), ["woord"; 199].join(" ")];
        let (a, b) = halves(&block).unwrap();
        assert_eq!(a.join(" ").split(' ').count(), 100);
        assert_eq!(b.join(" ").split(' ').count(), 100);
        assert!(halves(&[["woord"; 79].join(" ")]).is_none());
    }

    #[test]
    fn merged_lists_count_once_and_keep_the_limit() {
        let term = |text: &str, count, reason, heading| FoundTerm {
            text: text.into(),
            count,
            reason,
            heading,
        };
        let a = vec![
            term("Schonauwen", 2, TermReason::Model, false),
            term("KPI", 1, TermReason::Abbreviation, false),
        ];
        let b = vec![
            term("Schonauwen", 1, TermReason::Name, true),
            term("Marieke van der Steen", 1, TermReason::Names, false),
        ];
        let merged = merge_terms(&[a.clone(), b.clone()], MAX_DOCUMENT_TERMS);
        assert_eq!(
            merged,
            vec![
                term("Marieke van der Steen", 1, TermReason::Names, false),
                term("Schonauwen", 3, TermReason::Name, true),
                term("KPI", 1, TermReason::Abbreviation, false),
            ]
        );
        assert_eq!(merge_terms(&[a, b], 2).len(), 2);
        assert!(merge_terms(&[], 10).is_empty());
    }

    #[test]
    fn a_word_without_pieces_counts_as_unknown() {
        let p = pieces();
        assert_eq!(p.encode("coördinatieoverleg"), None);
        let text = "Het coördinatieoverleg met crème en koffie begint om tien uur.";
        let terms = terms_from_text(text, &p, NL);
        assert_eq!(terms.len(), 1, "{terms:?}");
        assert_eq!(
            (terms[0].text.as_str(), terms[0].reason),
            ("coördinatieoverleg", TermReason::Unknown)
        );
        // Not "known" either, for the model's words.
        assert_eq!(spelled("crème", &p), Spelled::Between);
    }

    #[test]
    fn list_markers_and_headings() {
        let terms = terms_from_text(
            "- Opening door Zuidrand\n• Bunnik\n3.1 Verkeer en vervoer\na) Lopik komt.\nEen lange zin over het project van Nieuwegein loopt door.",
            &Pieces::default(),
            NL,
        );
        // After a marker or a number, a word starts the line: "Verkeer" and "Bunnik" are not
        // names by their capital alone.
        let texts: Vec<(&str, bool)> = terms.iter().map(|t| (t.text.as_str(), t.heading)).collect();
        assert_eq!(texts, [("Zuidrand", true), ("Nieuwegein", false)]);
        assert!(numbered("1.") && numbered("12)") && numbered("a)") && numbered("3.1"));
        // Other line breaks end a line too: a soft line break (Word), a page break (PDF),
        // a carriage return.
        for text in [
            "Overleg\u{2028}Daarna spraken we Bunnik.",
            "Overleg\u{0c}Daarna spraken we Bunnik.",
            "Overleg\r\nDaarna spraken we Bunnik.",
            "Overleg\rDaarna spraken we Bunnik.",
        ] {
            let terms = terms_from_text(text, &Pieces::default(), NL);
            let texts: Vec<&str> = terms.iter().map(|t| t.text.as_str()).collect();
            assert_eq!(texts, ["Bunnik"], "{text:?}");
        }
        assert!(!numbered("2024") && !numbered("A)"));
    }
}
