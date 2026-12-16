//! The language spoken in a recording (ADR 0010), and what depends on it: the sound key that
//! joins spellings that sound alike, the keys for names, the language model's instructions, and
//! the words that join or are never names in a document.
//! The speech model is the same for every language.

use crate::vocabulary;
use serde::{Deserialize, Serialize};

/// The language spoken. Not called `Language`: FluidAudio exports one, and SttKit re-exports
/// these bindings.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
#[serde(rename_all = "lowercase")]
pub enum SpokenLanguage {
    #[default]
    Nl,
    En,
}

/// Replaces `from` by `to` at the start of `s` only.
fn start(s: &mut String, from: &str, to: &str) {
    if s.starts_with(from) {
        s.replace_range(..from.len(), to);
    }
}

/// A rough English sound key: spellings that sound alike map to the same letters ("Philips"
/// and "Filips", "Knight" and "Nite"). "sh" and "ch" become `X`, a letter no other rule makes.
pub fn english_sound(s: &str) -> String {
    let mut s = vocabulary::folded(s);
    for (from, to) in [
        ("kn", "n"),
        ("gn", "n"),
        ("pn", "n"),
        ("wr", "r"),
        ("ps", "s"),
        ("wh", "w"),
        ("x", "s"),
        ("gh", "g"),
    ] {
        start(&mut s, from, to);
    }
    for (from, to) in [
        // Consonant clusters.
        ("tch", "ch"),
        ("chr", "kr"),
        ("sch", "sk"),
        ("x", "ks"),
        // "sh" and "ch" sound alike.
        ("sh", "X"),
        ("ch", "X"),
        // Other consonants.
        ("ph", "f"),
        ("gh", ""),
        ("ck", "k"),
        ("dg", "j"),
        ("th", "t"),
        // c, q and z.
        ("ce", "se"),
        ("ci", "si"),
        ("cy", "si"),
        ("c", "k"),
        ("q", "k"),
        ("z", "s"),
        // Vowels.
        ("ay", "e"),
        ("ey", "e"),
        ("ai", "e"),
        ("ee", "i"),
        ("ea", "i"),
        ("ie", "i"),
        ("ei", "i"),
        ("y", "i"),
        ("oo", "u"),
        ("ou", "u"),
        ("aw", "o"),
        ("au", "o"),
    ] {
        s = s.replace(from, to);
    }
    if s.ends_with("mb") {
        s.pop();
    }
    // A silent e after a consonant ("Nite", "Catherine").
    let mut rev = s.chars().rev();
    if s.chars().count() > 3
        && rev.next() == Some('e')
        && rev.next().is_some_and(|c| !"aeiou".contains(c))
    {
        s.pop();
    }
    vocabulary::undoubled(&s)
}

/// The sound keys a name is grouped by: its own, and the one with "c" read as "k" (Cees and
/// Kees, Carl and Karl).
pub fn name_keys(s: &str, language: SpokenLanguage) -> [String; 2] {
    [
        vocabulary::sound_in(s, language),
        vocabulary::sound_in(&s.to_lowercase().replace('c', "k"), language),
    ]
}

const INSTRUCTIONS_NL: &str = "Je controleert een Nederlandse tekst die door spraakherkenning is \
uitgeschreven. Spraakherkenning hoort soms een woord verkeerd: er staat dan een woord dat \
ongeveer zo klinkt als wat er gezegd is, maar dat niet in de zin past, of een naam die verkeerd \
gespeld is. Zoek alleen zulke fouten. Verander niets wat klopt: geen stijl, geen zinsbouw, \
geen leestekens, geen hoofdletters. Neem bij elke verbetering de woorden letterlijk over zoals \
ze in de tekst staan (één tot vier woorden), en geef wat er gezegd moet zijn. Geef niets als \
alles klopt.";

const INSTRUCTIONS_EN: &str = "You are checking an English text written out by speech \
recognition. Speech recognition sometimes mishears a word: the text then has a word that sounds \
roughly like what was said but does not fit the sentence, or a name spelled wrong. Look only for \
such mistakes. Do not change anything that is right: no style, no sentence structure, no \
punctuation, no capitals. For each fix, copy the words exactly as they are in the text (one to \
four words), and give what must have been said. Give nothing if everything is right.";

/// The language model's instructions for finding misheard words (ADR 0007).
pub fn suggestion_instructions(language: SpokenLanguage) -> &'static str {
    match language {
        SpokenLanguage::Nl => INSTRUCTIONS_NL,
        SpokenLanguage::En => INSTRUCTIONS_EN,
    }
}

/// The prompt for one block of text: the word list's terms (if any), then the text.
pub fn suggestion_prompt(language: SpokenLanguage, terms: &[&str], text: &str) -> String {
    let (known, label) = match language {
        SpokenLanguage::Nl => ("Woorden en namen die in deze opname voorkomen", "Tekst"),
        SpokenLanguage::En => ("Words and names that occur in this recording", "Text"),
    };
    let known = if terms.is_empty() {
        String::new()
    } else {
        format!("{known}: {}.\n\n", terms.join(", "))
    };
    format!("{known}{label}:\n{text}")
}

// Word sets for finding names and terms in a document (`glossary.rs`, ADR 0010 section 4).

const PARTICLES_NL: &[&str] = &[
    "van", "de", "der", "den", "het", "ter", "ten", "te", "'t", "op", "in", "la", "le", "du", "da",
    "di", "el", "al", "bin", "ibn",
];

const PARTICLES_EN: &[&str] = &[
    "of", "the", "de", "van", "von", "der", "den", "da", "di", "du", "la", "le", "al", "el", "bin",
    "ibn", "and", "for",
];

#[rustfmt::skip]
const COMMON_NL: &[&str] = &[
    // Articles, pronouns and other small words.
    "de", "het", "een", "en", "van", "in", "op", "met", "voor", "aan", "bij", "door", "om",
    "over", "naar", "uit", "tot", "als", "maar", "of", "dat", "die", "dit", "deze", "er", "is",
    "zijn", "was", "wordt", "worden", "ook", "niet", "geen", "we", "wij", "ik", "je", "jij", "u",
    "hij", "zij", "ze",
    // Months and weekdays.
    "januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september",
    "oktober", "november", "december", "maandag", "dinsdag", "woensdag", "donderdag", "vrijdag",
    "zaterdag", "zondag",
    // Meeting boilerplate.
    "agenda", "notulen", "vergadering", "punt", "rondvraag", "sluiting", "opening", "welkom",
    "pauze", "bijlage", "bijlagen", "actiepunten", "besluit", "besluiten", "mededelingen",
    "verslag", "voorzitter", "aanwezig", "afwezig", "afgemeld",
];

#[rustfmt::skip]
const COMMON_EN: &[&str] = &[
    // Articles, pronouns and other small words.
    "the", "a", "an", "and", "of", "in", "on", "at", "to", "for", "with", "by", "from", "as",
    "or", "but", "is", "are", "was", "be", "it", "we", "i", "you", "he", "she", "they", "this",
    "that", "these", "those",
    // Months and weekdays.
    "january", "february", "march", "april", "may", "june", "july", "august", "september",
    "october", "november", "december", "monday", "tuesday", "wednesday", "thursday", "friday",
    "saturday", "sunday",
    // Meeting boilerplate.
    "agenda", "minutes", "meeting", "item", "items", "welcome", "break", "lunch", "aob",
    "action", "actions", "decision", "decisions", "appendix", "attachment", "chair", "present",
    "apologies",
    // Titles.
    "mr", "mrs", "ms", "dr",
];

/// Small words that join the words of a name ("Marieke van der Steen", "Raad van State",
/// "Bank of England"), lowercase.
pub fn particles(language: SpokenLanguage) -> &'static [&'static str] {
    match language {
        SpokenLanguage::Nl => PARTICLES_NL,
        SpokenLanguage::En => PARTICLES_EN,
    }
}

/// Titles before a name, lowercase. Written with a full stop ("dhr. Jansen", "Dr. Jones")
/// they end no sentence, and they are never a name or term on their own.
pub fn titles(language: SpokenLanguage) -> &'static [&'static str] {
    match language {
        SpokenLanguage::Nl => &["dhr", "mevr", "mw", "dr", "prof", "ir", "drs", "mr"],
        SpokenLanguage::En => &["mr", "mrs", "ms", "dr", "prof"],
    }
}

/// Particles that only join two capitalized words, written in lowercase ("Department for
/// Transport"), and never start a name.
pub fn connectors(language: SpokenLanguage) -> &'static [&'static str] {
    match language {
        SpokenLanguage::Nl => &[],
        SpokenLanguage::En => &["and", "for"],
    }
}

/// Particles that join the words of a name but start none: "Bank of England" and "Bergen op
/// Zoom" give no "Of England" or "Op Zoom", and "In de Raad van State" at the start of a
/// sentence is "Raad van State".
pub fn not_surnames(language: SpokenLanguage) -> &'static [&'static str] {
    match language {
        SpokenLanguage::Nl => &["het", "in", "op"],
        SpokenLanguage::En => &["of", "the", "and", "for"],
    }
}

/// Words that are never names or terms on their own, lowercase: small words, the months and
/// weekdays ("Mei"), and the words every agenda has.
pub fn common(language: SpokenLanguage) -> &'static [&'static str] {
    match language {
        SpokenLanguage::Nl => COMMON_NL,
        SpokenLanguage::En => COMMON_EN,
    }
}

const GLOSSARY_INSTRUCTIONS_NL: &str = "Je leest een stuk voor een vergadering (een agenda, \
notulen, een presentatie of een uitnodiging). Geef de namen en vaktermen die erin staan en die \
spraakherkenning verkeerd zou kunnen schrijven: namen van mensen, organisaties, plaatsen en \
projecten, afkortingen en vakjargon. Neem elk woord letterlijk over zoals het in de tekst staat, \
met hoofdletters, één tot vier woorden, zonder woorden ervoor of erna. Geen gewone woorden, geen \
getallen, data of nummers van stukken. Geef niets als er geen zijn.";

const GLOSSARY_INSTRUCTIONS_EN: &str = "You are reading a document for a meeting (an agenda, \
minutes, a presentation or an invitation). List the names and technical terms in it that speech \
recognition could get wrong: names of people, organizations, places and projects, abbreviations \
and jargon. Copy each one exactly as it is written in the text, with its capitals, one to four \
words, without words before or after it. No ordinary words, no numbers, dates or document \
numbers. Give nothing if there are none.";

/// The language model's instructions for finding names and terms in a document (ADR 0010).
pub fn glossary_instructions(language: SpokenLanguage) -> &'static str {
    match language {
        SpokenLanguage::Nl => GLOSSARY_INSTRUCTIONS_NL,
        SpokenLanguage::En => GLOSSARY_INSTRUCTIONS_EN,
    }
}

/// The prompt for one block of a document.
pub fn glossary_prompt(language: SpokenLanguage, block: &str) -> String {
    match language {
        SpokenLanguage::Nl => format!("Tekst:\n{block}"),
        SpokenLanguage::En => format!("Text:\n{block}"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn english_rules_at_the_start_and_end() {
        assert_eq!(english_sound("Knight"), "nit");
        assert_eq!(english_sound("Wright"), english_sound("rite"));
        assert_eq!(english_sound("Xavier"), english_sound("Savier"));
        assert_eq!(english_sound("lamb"), "lam");
        // A short word keeps its e.
        assert_eq!(english_sound("the"), "te");
    }

    #[test]
    fn the_dutch_prompt_is_unchanged() {
        assert_eq!(
            suggestion_prompt(SpokenLanguage::Nl, &["Kees", "FluidAudio"], "dat klopt."),
            "Woorden en namen die in deze opname voorkomen: Kees, FluidAudio.\n\nTekst:\ndat klopt."
        );
        assert_eq!(
            suggestion_prompt(SpokenLanguage::Nl, &[], "dat klopt."),
            "Tekst:\ndat klopt."
        );
    }

    #[test]
    fn the_glossary_instructions_are_whole() {
        let nl = "Je leest een stuk voor een vergadering (een agenda, notulen, een presentatie of een uitnodiging). Geef de namen en vaktermen die erin staan en die spraakherkenning verkeerd zou kunnen schrijven: namen van mensen, organisaties, plaatsen en projecten, afkortingen en vakjargon. Neem elk woord letterlijk over zoals het in de tekst staat, met hoofdletters, één tot vier woorden, zonder woorden ervoor of erna. Geen gewone woorden, geen getallen, data of nummers van stukken. Geef niets als er geen zijn.";
        let en = "You are reading a document for a meeting (an agenda, minutes, a presentation or an invitation). List the names and technical terms in it that speech recognition could get wrong: names of people, organizations, places and projects, abbreviations and jargon. Copy each one exactly as it is written in the text, with its capitals, one to four words, without words before or after it. No ordinary words, no numbers, dates or document numbers. Give nothing if there are none.";
        assert_eq!(glossary_instructions(SpokenLanguage::Nl), nl);
        assert_eq!(glossary_instructions(SpokenLanguage::En), en);
        assert_eq!(
            glossary_prompt(SpokenLanguage::Nl, "Agenda\nOpening"),
            "Tekst:\nAgenda\nOpening"
        );
        assert_eq!(glossary_prompt(SpokenLanguage::En, "x"), "Text:\nx");
    }
}
