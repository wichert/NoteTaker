//! Links, mail addresses and file names in a document's text. Nobody says them, so
//! `glossary.rs` takes them out before it looks for words: they never become word-list entries,
//! and neither do their pieces.
//!
//! What can't be told apart stays in the text: losing somebody's name costs more than an
//! ordinary word that a person can remove from the list.

use crate::language::{self, SpokenLanguage};
use std::ops::Range;

/// Stands in the text for (a word of) a link, mail address or file name: "object replacement
/// character", which Word documents already have where a picture was.
pub(crate) const LEFT_OUT: char = '\u{fffc}';

/// What a domain ends in. Not every one there is: a link that has another one is still found by
/// its scheme, "www." or parameters.
#[rustfmt::skip]
const TOP_LEVEL: &[&str] = &[
    "com", "org", "net", "info", "biz", "edu", "gov", "mil", "int", "eu", "io", "ai", "app",
    "dev", "cloud", "online", "site", "shop", "store", "tech", "digital", "live", "link", "page",
    "news", "xyz", "nu", "me", "tv", "co", "ly", "gle", "ms", "amsterdam", "frl", "brussels",
    "gent", "vlaanderen", "nl", "be", "de", "fr", "uk", "ie", "at", "ch", "li", "lu", "it", "es",
    "pt", "dk", "no", "se", "fi", "is", "ee", "lv", "lt", "pl", "cz", "sk", "hu", "ro", "bg",
    "hr", "si", "rs", "gr", "cy", "mt", "tr", "ua", "ru", "us", "ca", "mx", "br", "au", "nz",
    "jp", "cn", "kr", "in", "id", "sg", "za", "sr", "aw", "cw", "to", "so", "gg", "sh",
];

/// Those that are also words, besides the language's own small words ("de", "is"): after a full
/// stop without a space ("klaar.nu verder") they make no domain without a path.
const WORDS_TOO: &[&str] = &["nu", "me", "no", "so", "to", "us", "live", "online"];

/// Extensions of file names: documents, pictures, sound and film, data. Not those that are in
/// the names of products ("Node.js").
#[rustfmt::skip]
const EXTENSIONS: &[&str] = &[
    "docx", "docm", "dotx", "rtf", "odt", "ods", "odp", "odg", "pdf", "txt", "epub",
    "xls", "xlsx", "xlsm", "xlsb", "csv", "tsv", "ppt", "pptx", "pptm", "pps", "ppsx", "potx",
    "vsd", "vsdx", "mpp", "eml", "msg", "ics", "vcf", "htm", "html", "xml", "json", "yaml",
    "yml", "css", "php", "aspx", "sql", "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff",
    "heic", "webp", "svg", "psd", "eps", "indd", "dwg", "dxf", "mp3", "mp4", "m4a", "m4v", "wav",
    "aac", "flac", "ogg", "mov", "avi", "mkv", "wmv", "webm", "srt", "vtt", "rar", "7z", "gz",
    "tgz", "exe", "dmg",
];

/// Extensions that are also words: not with only a first capital, which starts a sentence after
/// a full stop without a space ("done.Pages 3 and 4").
const WORD_EXTENSIONS: &[&str] = &["doc", "zip", "tar", "pages", "numbers", "key", "log", "md"];

#[rustfmt::skip]
const MONTHS: &[&str] = &[
    "januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september",
    "oktober", "november", "december",
    "january", "february", "march", "may", "june", "july", "august", "october",
];
/// What follows the name of a file, besides dates and numbers ("Begroting 2025 definitief.xlsx").
const VERSIONS: &[&str] = &[
    "versie",
    "concept",
    "definitief",
    "def",
    "kopie",
    "version",
    "draft",
    "final",
    "copy",
];
/// A file name with spaces is looked for at most this many words back.
const MAX_NAME_WORDS: usize = 8;
/// More bytes than this without a space is data, not text (a table or JSON on one line). It is
/// left out whole: looking for many links in one word takes the square of its length.
const MAX_WORD_BYTES: usize = 2000;

const QUOTES: [char; 8] = ['"', '“', '”', '„', '«', '»', '‘', '’'];

fn alnum(c: char) -> bool {
    c.is_alphanumeric()
}

/// A line's `words` with [`LEFT_OUT`] for each link, mail address and file name; the
/// punctuation around them stays. `skip` is how many words the list marker takes, and `marker`
/// whether there is one (it may be stuck to its word).
/// `broken` goes from line to line of a paragraph: the last character of a link that ran to the
/// end of the line before, so may go on in this one (see [`goes_on`]).
pub(crate) fn without_links(
    words: &[&str],
    skip: usize,
    marker: bool,
    broken: &mut Option<char>,
    language: SpokenLanguage,
) -> Vec<String> {
    let mut out: Vec<String> = Vec::with_capacity(words.len());
    let mut open = broken.take();
    for (i, word) in words.iter().enumerate() {
        let mut kept = String::new();
        let mut rest = *word;
        let cut = open.take();
        if word.len() > MAX_WORD_BYTES {
            out.push(LEFT_OUT.to_string());
            continue;
        }
        if i == 0 && !marker && cut.is_some_and(|last| goes_on(last, word)) {
            let end = link_end(word, 0);
            kept.push(LEFT_OUT);
            rest = &word[end..];
            open = last_char(word, end);
        }
        while let Some((range, kind)) = find(rest, language) {
            if kind == Kind::File && rest.len() == word.len() && range.start == 0 {
                // Not back over another one.
                let first = out.iter().rposition(|w| w.contains(LEFT_OUT));
                let first = first.map_or(skip, |j| j + 1);
                let after = &rest[range.end..];
                let last = i + 1 == words.len();
                let from = first + name_start(&words[first..=i], after, last, language);
                out[from..].fill(LEFT_OUT.to_string());
            }
            kept.push_str(&rest[..range.start]);
            kept.push(LEFT_OUT);
            open = last_char(rest, range.end).filter(|_| kind == Kind::Link);
            rest = &rest[range.end..];
        }
        kept.push_str(rest);
        out.push(kept);
    }
    *broken = open;
    out
}

/// The last character before `end`, if that is the end of `w`.
fn last_char(w: &str, end: usize) -> Option<char> {
    w[end..].is_empty().then(|| w.chars().next_back()).flatten()
}

/// Whether a line's first `word` goes on with the link that ended the line before with `last`.
/// A link that ends in the middle ("…?utm_source=", "…/bewoners-") does. After any other, which
/// may well be whole, only a word that looks like a piece of a link and little else does:
/// "https://example.nl/" is often the end of a sentence, and "Houten/Utrecht" its next word.
fn goes_on(last: char, word: &str) -> bool {
    if "-_=&%".contains(last) {
        return word.starts_with(|c: char| alnum(c) || "/%_=&?".contains(c));
    }
    let between = |sign: char| {
        word.match_indices(sign).any(|(i, _)| {
            word[..i].ends_with(alnum) && word[i + sign.len_utf8()..].starts_with(alnum)
        })
    };
    let escaped = word.match_indices('%').any(|(i, _)| {
        word.get(i + 1..i + 3)
            .is_some_and(|h| h.bytes().all(|b| b.is_ascii_hexdigit()))
    });
    if escaped || between('_') || between('=') || between('?') {
        return true;
    }
    if word.strip_prefix('/').is_some_and(|r| r.starts_with(alnum)) {
        return true;
    }
    // "nieuws/2024/voorjaar", "aanmelden-voor-de-nieuwsbrief", and after a slash
    // "Nieuwsbrief-maart-2024"; but not "BW/2024/117", "Bergen-op-Zoom", "covid-19-aanpak".
    let hyphens = word.matches('-').count();
    let numbered = word
        .trim_end_matches(|c| !alnum(c))
        .ends_with(|c: char| c.is_ascii_digit());
    (word.starts_with(char::is_lowercase) && (word.matches('/').count() >= 2 || hyphens >= 3))
        || (last == '/'
            && (hyphens >= 3
                || (hyphens == 2 && numbered && word.starts_with(char::is_alphabetic))))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Link,
    Mail,
    File,
}

/// The first link, mail address or file name in a word.
fn find(w: &str, language: SpokenLanguage) -> Option<(Range<usize>, Kind)> {
    [
        (link(w), Kind::Link),
        (mail(w), Kind::Mail),
        (domain(w, language), Kind::Link),
        (parameters(w), Kind::Link),
        (file(w), Kind::File),
    ]
    .into_iter()
    .filter_map(|(range, kind)| Some((range?, kind)))
    // Of those that start at the same place, the first in this list.
    .min_by_key(|(range, _)| range.start)
}

/// Where a link that starts at `from` ends: at a quote or angle bracket, or at the end of the
/// word, without the punctuation after it.
fn link_end(w: &str, from: usize) -> usize {
    let body = &w[from..];
    let stop = body
        .find(|c: char| QUOTES.contains(&c) || "<>|".contains(c))
        .unwrap_or(body.len());
    let body = body[..stop].trim_end_matches(|c: char| ".,;:!?')]}*…".contains(c));
    from + body.len()
}

/// A link with a scheme ("https://…"), or that starts with "www.".
fn link(w: &str) -> Option<Range<usize>> {
    let scheme = w.find("://").map(|i| {
        let name = |c: char| c.is_ascii_alphanumeric() || "+-.".contains(c);
        let start = w[..i].trim_end_matches(name).len();
        start..link_end(w, i + 3).max(i + 3)
    });
    let www = w
        .char_indices()
        .find(|&(i, _)| {
            w.get(i..i + 4)
                .is_some_and(|s| s.eq_ignore_ascii_case("www."))
                && w[i + 4..].starts_with(alnum)
                && !w[..i].ends_with(alnum)
        })
        .map(|(i, _)| i..link_end(w, i));
    [scheme, www].into_iter().flatten().min_by_key(|r| r.start)
}

fn host_char(c: char) -> bool {
    alnum(c) || matches!(c, '-' | '_' | '.')
}

/// The byte range of the run of host characters that starts at `from`, without full stops
/// around it.
fn host(w: &str, from: usize) -> Range<usize> {
    let run = &w[from..];
    let run = &run[..run.find(|c| !host_char(c)).unwrap_or(run.len())];
    let start = from + run.len() - run.trim_start_matches('.').len();
    start..start + run.trim_matches('.').len()
}

/// "jan@example.nl", with what is asked of it ("?subject=…").
fn mail(w: &str) -> Option<Range<usize>> {
    w.match_indices('@').find_map(|(at, _)| {
        let start = w[..at]
            .trim_end_matches(|c| host_char(c) || matches!(c, '+' | '%'))
            .len();
        let host = host(w, at + 1);
        let top = w[host.clone()].rsplit_once('.')?.1;
        if start == at || top.len() < 2 || !top.chars().all(char::is_alphabetic) {
            return None;
        }
        let end = match w[host.end..].starts_with('?') {
            true => link_end(w, host.end).max(host.end),
            false => host.end,
        };
        Some(start..end)
    })
}

/// Whether `word` is written like a domain ("example.nl", also "Example.nl"). "Booking.com" is
/// one too, so a capital inside a sentence can still make it a name.
pub(crate) fn is_domain(word: &str) -> bool {
    word.rsplit_once('.').is_some_and(|(name, top)| {
        TOP_LEVEL.contains(&top)
            && name.split('.').all(|l| !l.is_empty())
            && name.contains(char::is_alphabetic)
    })
}

/// A domain with what comes after it ("example.nl/pad", "Example.nl?id=1", "EXAMPLE.NL/PAD"),
/// or on its own if it is all lowercase ("example.nl"). Not "ASP.NET/C#" or "Node.js/React".
fn domain(w: &str, language: SpokenLanguage) -> Option<Range<usize>> {
    let mut from = 0;
    while let Some(i) = w[from..].find(host_char) {
        let run = host(w, from + i);
        let name = &w[run.clone()];
        let after = &w[run.end..];
        let mut next = after.chars().skip(1);
        let path = match after.chars().next() {
            Some('/') => true,
            Some('?' | '#') => next.next().is_some_and(alnum),
            Some(':') => next.next().is_some_and(|c| c.is_ascii_digit()),
            _ => false,
        };
        let shouted = !name.contains(char::is_lowercase)
            && !name.ends_with(".NET")
            && is_domain(&name.to_lowercase());
        if path && (is_domain(name) || shouted) {
            return Some(run.start..link_end(w, run.start).max(run.end));
        }
        let word = |top: &str| {
            WORDS_TOO.contains(&top)
                || language::common(language).contains(&top)
                || language::particles(language).contains(&top)
        };
        if is_domain(name)
            && !name.contains(char::is_uppercase)
            && !name.rsplit('.').next().is_some_and(word)
        {
            return Some(run);
        }
        from = (from + i + 1).max(run.end);
        from += w[from..].find(|c| !host_char(c)).unwrap_or(0);
    }
    None
}

/// Parameters on their own ("utm_source=nieuwsbrief", "?id=1234&page=2").
fn parameters(w: &str) -> Option<Range<usize>> {
    let first = w.find('=')?;
    let value = &w[first + 1..];
    if !value.starts_with(|c: char| alnum(c) || c == '%') {
        return None;
    }
    let start = w[..first]
        .trim_end_matches(|c: char| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.'))
        .len();
    let key = &w[start..first];
    let several = value
        .split_once('&')
        .is_some_and(|(_, rest)| rest.contains('='));
    let keyed = key.starts_with(|c: char| c.is_ascii_alphabetic())
        && (several || !key.contains(char::is_uppercase));
    keyed.then(|| start..link_end(w, start))
}

/// A file name, with its path ("docs/Notulen_2024-03.docx", "bijlage2.PDF").
fn file(w: &str) -> Option<Range<usize>> {
    w.match_indices('.').find_map(|(dot, _)| {
        let mut end = extension(w, dot)?;
        let stem = &w[..dot];
        if !stem.contains(alnum) || !stem.ends_with(|c| alnum(c) || ")]_-".contains(c)) {
            return None;
        }
        // "Notulen.docx.pdf", "Notulen.docx-bestand".
        loop {
            let after = &w[end..];
            if let Some(e) = extension(w, end) {
                end = e;
            } else if after.starts_with(['-', '_']) && after[1..].starts_with(alnum) {
                let more = after.find(|c| !alnum(c) && c != '-' && c != '_');
                end += more.unwrap_or(after.len());
            } else {
                break;
            }
        }
        // "Notulen(1).docx" goes back to the start of the word.
        if stem.ends_with([')', ']']) {
            return Some(0..end);
        }
        let separator = |&(i, c): &(usize, char)| {
            "\"“”„«»‘<>|=,;()[]{}*•".contains(c)
                || (c == ':' && !w[i + 1..].starts_with(['/', '\\']))
        };
        let last = stem.char_indices().rev().find(separator);
        let from = last.map_or(0, |(i, c)| i + c.len_utf8());
        let start = from + stem[from..].find(alnum)?;
        Some(start..end)
    })
}

/// The end of the known extension that starts with the full stop at `dot`.
fn extension(w: &str, dot: usize) -> Option<usize> {
    let ext = w[dot..].strip_prefix('.')?;
    let ext = &ext[..ext.find(|c| !alnum(c)).unwrap_or(ext.len())];
    let lower = ext.to_lowercase();
    let sentence = ext.starts_with(char::is_uppercase) && ext.contains(char::is_lowercase);
    let known = EXTENSIONS.contains(&lower.as_str())
        || (WORD_EXTENSIONS.contains(&lower.as_str()) && !sentence);
    known.then_some(dot + 1 + ext.len())
}

/// Where in `words` the file name with spaces starts that ends in the last of them ("Notulen
/// maart 2024.docx"); the last if it is one word. `after` is what follows the name in that word,
/// and `last` says whether that word ends the line.
///
/// Between quotes it is all of it. After a comma, semicolon, colon or opening bracket it is what
/// follows, if that is only capitalized words, dates and particles. So is a whole line of those
/// (a list of attachments), and a path from its root. Anywhere else a name that ends in a date,
/// number or version goes back to the nearest capitalized word and no further: the word before
/// that may be somebody's name ("Morgen stuurt Marieke Begroting 2024.xlsx").
fn name_start(words: &[&str], after: &str, last: bool, language: SpokenLanguage) -> usize {
    let i = words.len() - 1;
    let first = i.saturating_sub(MAX_NAME_WORDS);
    let quote = |c: char| QUOTES.contains(&c) || c == '\'';
    if after.starts_with(quote) {
        for j in (first..i).rev() {
            if words[j].trim_start_matches(['(', '[']).starts_with(quote) {
                return j;
            }
            if words[j].ends_with(quote) {
                break;
            }
        }
    }
    let capital = |w: &str| {
        w.trim_start_matches(|c| !alnum(c))
            .starts_with(char::is_uppercase)
    };
    // "12", "maart", "v2", "(def)", "-".
    let dated = |w: &str| {
        w.to_lowercase()
            .split(|c| !alnum(c))
            .filter(|p| !p.is_empty())
            .all(|p| {
                p.trim_start_matches('v')
                    .starts_with(|c: char| c.is_ascii_digit())
                    || MONTHS.contains(&p)
                    || VERSIONS.contains(&p)
            })
    };
    // "of the", but not "and": "Aan: Jan en Notulen.docx".
    let joins = |w: &str| {
        language::particles(language).contains(&w) && !language::connectors(language).contains(&w)
    };
    // "/Users/Jan/Mijn", "C:\Stukken\Raad".
    let rooted =
        |w: &str| w.contains('\\') || w.strip_prefix('/').is_some_and(|r| r.starts_with(alnum));
    let mut whole = first == 0 && last && !after.contains('.');
    for j in (first..i).rev() {
        let w = words[j];
        if w.ends_with([',', ';', ':']) {
            return j + 1;
        }
        if rooted(w) {
            return j;
        }
        let bracket = w.starts_with(['(', '[']);
        let bare = w.trim_start_matches(['(', '[']);
        if bare.ends_with(['.', '!', '?', ')', ']'])
            || !(capital(bare) || dated(bare) || joins(bare))
        {
            whole = false;
            break;
        }
        if bracket {
            return j;
        }
    }
    if whole {
        return 0;
    }
    let name = words[i].strip_suffix(after).unwrap_or(words[i]);
    let stem = name.rsplit_once('.').map_or(name, |(stem, _)| stem);
    // "Marieke Concept.docx", but "Budget 2024 Final.docx".
    if !dated(stem) || (capital(stem) && !(i > first && dated(words[i - 1]))) {
        return i;
    }
    let mut start = i;
    for j in (first..i).rev() {
        let w = words[j];
        if capital(w) && w.ends_with(alnum) {
            start = j;
        }
        // On over a capitalized month or version ("Budget March 2024.docx").
        if !dated(w) || w.ends_with([',', ';', ':', '.', '!', '?']) {
            break;
        }
    }
    start
}
