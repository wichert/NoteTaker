//! Token → word merging and sentence building, shared by every engine adapter.

use crate::{Sentence, Token, Word};
use std::ops::Range;

fn is_punct(s: &str) -> bool {
    !s.is_empty()
        && s.chars().all(|c| {
            c.is_ascii_punctuation() || matches!(c, '…' | '“' | '”' | '‘' | '’' | '«' | '»')
        })
}

/// Merge SentencePiece sub-word tokens into words. A token that starts with '▁'
/// (or a space) begins a new word; other tokens continue the current word.
/// Stand-alone punctuation is attached to the previous word.
pub fn words_from_sentencepiece(tokens: &[Token]) -> Vec<Word> {
    sentencepiece_words(tokens)
        .into_iter()
        .map(|(w, _)| w)
        .collect()
}

/// [`words_from_sentencepiece`], with the range of tokens each word came from.
pub fn sentencepiece_words(tokens: &[Token]) -> Vec<(Word, Range<usize>)> {
    let mut words: Vec<(Word, Range<usize>)> = Vec::new();
    for (i, t) in tokens.iter().enumerate() {
        let starts_word = t.text.starts_with('▁') || t.text.starts_with(' ');
        let clean = t.text.trim_start_matches(['▁', ' ']);
        let attach = !starts_word || (is_punct(clean) && !words.is_empty());
        match words.last_mut() {
            Some((w, range)) if attach => {
                if w.text.is_empty() {
                    w.start = t.start;
                }
                w.text.push_str(clean);
                w.end = t.end;
                w.confidence = w.confidence.min(t.confidence);
                range.end = i + 1;
            }
            _ => words.push((
                Word {
                    text: clean.to_string(),
                    start: t.start,
                    end: t.end,
                    confidence: t.confidence,
                    edited: false,
                },
                i..i + 1,
            )),
        }
    }
    words.retain(|(w, _)| !w.text.is_empty());
    words
}

/// Engines that already return words: trim them and attach stand-alone punctuation.
pub fn words_from_word_tokens(tokens: &[Token]) -> Vec<Word> {
    word_token_words(tokens)
        .into_iter()
        .map(|(w, _)| w)
        .collect()
}

/// [`words_from_word_tokens`], with the range of tokens each word came from.
pub fn word_token_words(tokens: &[Token]) -> Vec<(Word, Range<usize>)> {
    let mut words: Vec<(Word, Range<usize>)> = Vec::new();
    for (i, t) in tokens.iter().enumerate() {
        let clean = t.text.trim();
        if clean.is_empty() {
            continue;
        }
        match words.last_mut() {
            Some((w, range)) if is_punct(clean) => {
                w.text.push_str(clean);
                w.end = t.end;
                range.end = i + 1;
            }
            _ => words.push((
                Word {
                    text: clean.to_string(),
                    start: t.start,
                    end: t.end,
                    confidence: t.confidence,
                    edited: false,
                },
                i..i + 1,
            )),
        }
    }
    words
}

/// Whether `word` ends a sentence (terminal punctuation, maybe followed by a closing quote).
pub(crate) fn ends_sentence(word: &str) -> bool {
    let core = word.trim_end_matches(['"', '\'', ')', ']', '”', '’', '»']);
    core.ends_with(['.', '?', '!', '…'])
}

/// Group words into sentences on terminal punctuation.
pub fn build_sentences(words: Vec<Word>) -> Vec<Sentence> {
    let mut sentences = Vec::new();
    let mut cur: Vec<Word> = Vec::new();
    for w in words {
        let end = ends_sentence(&w.text);
        cur.push(w);
        if end {
            sentences.push(make_sentence(std::mem::take(&mut cur)));
        }
    }
    if !cur.is_empty() {
        sentences.push(make_sentence(cur));
    }
    sentences
}

pub(crate) fn make_sentence(words: Vec<Word>) -> Sentence {
    Sentence {
        start: words.first().map(|w| w.start).unwrap_or(0.0),
        end: words.last().map(|w| w.end).unwrap_or(0.0),
        text: words
            .iter()
            .map(|w| w.text.as_str())
            .collect::<Vec<_>>()
            .join(" "),
        words,
        speaker: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(text: &str, start: f64, end: f64) -> Token {
        Token {
            text: text.into(),
            start,
            end,
            confidence: 0.9,
        }
    }

    #[test]
    fn merges_sentencepiece() {
        let w = words_from_sentencepiece(&[
            t("▁Goede", 0.0, 0.3),
            t("morgen", 0.3, 0.6),
            t(",", 0.6, 0.62),
            t("▁alle", 0.7, 0.9),
            t("maal", 0.9, 1.1),
            t(".", 1.1, 1.12),
            t("▁Hoe", 1.3, 1.5),
            t("▁gaat", 1.5, 1.7),
            t("▁het", 1.7, 1.8),
            t("?", 1.8, 1.82),
        ]);
        let texts: Vec<_> = w.iter().map(|w| w.text.as_str()).collect();
        assert_eq!(texts, ["Goedemorgen,", "allemaal.", "Hoe", "gaat", "het?"]);
        assert_eq!(w[1].start, 0.7);
        assert_eq!(w[1].end, 1.12);
        let s = build_sentences(w);
        assert_eq!(s.len(), 2);
        assert_eq!(s[0].text, "Goedemorgen, allemaal.");
        assert_eq!((s[1].start, s[1].end), (1.3, 1.82));
    }

    #[test]
    fn word_tokens_with_spaces() {
        let w =
            words_from_word_tokens(&[t(" Dag", 0.0, 0.2), t(" Jan", 0.2, 0.4), t(".", 0.4, 0.41)]);
        let texts: Vec<_> = w.iter().map(|w| w.text.as_str()).collect();
        assert_eq!(texts, ["Dag", "Jan."]);
    }
}
