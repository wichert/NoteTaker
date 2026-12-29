//! Merging two edited versions of a transcript (sync, ADR 0012).
//!
//! Two devices may each change the same finished recording: one fixes a word, the other names a
//! speaker. [`Transcript::merge`] takes the last version both had (the base) and puts both sides'
//! changes together. Where they changed the same thing, the preferred side (the latest edit) wins.
//!
//! Words are compared as one list over the whole transcript, not per segment: one fix can take
//! words from two segments. An edit leaves all other words exactly as they were
//! ([`Transcript::edit_words`]), so what is equal in the base and a side is the same word.
//!
//! The same merge undoes an older change while keeping what came after it: the base is the
//! transcript after the change, "theirs" the one before it, and "mine", the transcript now, is
//! preferred.
//! One thing it can't take back: removed words whose neighbours on both sides were removed since.

use crate::suggestions::{StoredSuggestion, SuggestionKind};
use crate::text::make_sentence;
use crate::{Segment, Sentence, Speaker, Transcript, Word};
use serde::{Deserialize, Serialize};
use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ops::Range;

/// Whose change stays where both sides changed the same thing.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "uniffi", derive(uniffi::Enum))]
pub enum MergeSide {
    Mine,
    Theirs,
}

/// A side counts as having merged a speaker into another only when the speaker had at least this
/// many separate turns: one turn given to someone else looks the same, and says nothing about
/// what the other side gave to that speaker.
const MERGED_MIN_TURNS: usize = 2;

type Label = Option<u32>;

/// A word with where it is and who says it.
#[derive(Clone, Debug)]
struct Flat {
    word: Word,
    /// The index of its segment.
    segment: usize,
    speaker: Label,
    /// The last word of its sentence.
    last: bool,
}

/// Base words that a side replaced, and what with. Either may be empty (words added or removed).
#[derive(Clone, Debug, PartialEq)]
struct Hunk {
    base: Range<usize>,
    side: Range<usize>,
}

/// One side, compared with the base.
struct Side {
    words: Vec<Flat>,
    /// Per base word: the same word on this side, if it is still there unchanged.
    kept: Vec<Option<usize>>,
    /// The changes, in order.
    hunks: Vec<Hunk>,
    /// Per base word: who says it here; `None` when it was removed. For a replaced word, who
    /// says the words it was replaced with.
    said: Vec<Option<Label>>,
    /// Per word of this side: the base word it is, or the first one it replaces. For an added
    /// word, that of its neighbour in the sentence, if it has one.
    anchor: Vec<Option<usize>>,
    names: BTreeMap<u32, Option<String>>,
}

/// A word of the result, with who says it and whether a sentence ends after it.
struct Out {
    word: Word,
    segment: usize,
    speaker: Label,
    last: bool,
    /// The base words it is or replaces; empty for an added word.
    base: Range<usize>,
    /// The side it is from, when both changed it.
    disputed: Option<MergeSide>,
    /// Whether a sentence ends just before it on the side it is from.
    fresh: bool,
}

/// Three-way: what only one side changed is that side's; what both changed is the preferred one's.
fn three<T: PartialEq>(base: &T, mine: T, theirs: T, prefer: MergeSide) -> T {
    if mine == *base {
        theirs
    } else if theirs == *base || mine == theirs {
        mine
    } else {
        match prefer {
            MergeSide::Mine => mine,
            MergeSide::Theirs => theirs,
        }
    }
}

fn flatten(t: &Transcript) -> Vec<Flat> {
    let mut out = Vec::new();
    for (segment, seg) in t.segments.iter().enumerate() {
        for sentence in &seg.sentences {
            let n = sentence.words.len();
            out.extend(sentence.words.iter().enumerate().map(|(i, w)| Flat {
                word: w.clone(),
                segment,
                speaker: sentence.speaker,
                last: i + 1 == n,
            }));
        }
    }
    out
}

fn key(w: &Word) -> (u64, u64, &str, bool) {
    (w.start.to_bits(), w.end.to_bits(), &w.text, w.edited)
}

/// Splits a change into the separate edits it was made of. An edit's words begin when the first
/// word they replace did and end when the last one did ([`Transcript::edit_words`]), so base
/// words before, between or after those were removed: a change of its own. The words of an edit
/// over two segments are all in the first one; they only match words of that segment.
fn split(base: &[Flat], side: &[Flat], hunk: Hunk, out: &mut Vec<Hunk>) {
    let (b_end, s_end) = (hunk.base.end, hunk.side.end);
    let (mut b, mut s) = (hunk.base.start, hunk.side.start);
    let mut cut = |i: usize, j: usize| {
        if b <= i && (b < i || s < j) {
            out.push(Hunk {
                base: b..i,
                side: s..j,
            });
            (b, s) = (i, j);
        }
    };
    // The first base words that don't start, or end, before the side's word.
    let (mut starts, mut ends) = (hunk.base.start, hunk.base.start);
    for j in hunk.side.clone() {
        let new = &side[j];
        while starts < b_end && base[starts].word.start < new.word.start {
            starts += 1;
        }
        let same = base[..b_end].get(starts);
        if same.is_some_and(|w| w.word.start == new.word.start && w.segment == new.segment) {
            cut(starts, j);
        }
        while ends < b_end && base[ends].word.end < new.word.end {
            ends += 1;
        }
        let same = base[..b_end].get(ends);
        if same.is_some_and(|w| w.word.end == new.word.end && w.segment == new.segment) {
            ends += 1;
            cut(ends, j + 1);
        }
    }
    cut(b_end, s_end);
}

impl Side {
    fn new(base: &[Flat], t: &Transcript) -> Side {
        let words = flatten(t);
        let mut places: HashMap<_, Vec<usize>> = HashMap::new();
        for (i, f) in base.iter().enumerate() {
            places.entry(key(&f.word)).or_default().push(i);
        }
        let mut kept = vec![None; base.len()];
        let mut hunks = Vec::new();
        // The first base word and side word after the last one that is the same.
        let (mut b, mut s) = (0, 0);
        for (j, f) in words.iter().enumerate() {
            let same = places.get(&key(&f.word)).and_then(|p| {
                // The same word twice at one moment: the one in the same place.
                let place = b + (j - s);
                let left = p.iter().copied().filter(|&i| i >= b);
                left.min_by_key(|i| i.abs_diff(place))
            });
            if let Some(i) = same {
                if b < i || s < j {
                    let hunk = Hunk {
                        base: b..i,
                        side: s..j,
                    };
                    split(base, &words, hunk, &mut hunks);
                }
                kept[i] = Some(j);
                (b, s) = (i + 1, j + 1);
            }
        }
        if b < base.len() || s < words.len() {
            let hunk = Hunk {
                base: b..base.len(),
                side: s..words.len(),
            };
            split(base, &words, hunk, &mut hunks);
        }
        let mut side = Side {
            said: Vec::new(),
            anchor: vec![None; words.len()],
            words,
            kept,
            hunks,
            names: t.speakers.iter().map(|s| (s.id, s.name.clone())).collect(),
        };
        for (i, j) in side.kept.iter().enumerate() {
            if let Some(j) = j {
                side.anchor[*j] = Some(i);
            }
        }
        for h in &side.hunks {
            let at = if !h.base.is_empty() {
                Some(h.base.start)
            } else if h.side.start > 0 && !side.words[h.side.start - 1].last {
                side.anchor[h.side.start - 1]
            } else if !h.side.is_empty() && !side.words[h.side.end - 1].last {
                side.anchor[h.side.end]
            } else {
                None
            };
            side.anchor[h.side.clone()].fill(at);
        }
        side.listen();
        side
    }

    /// Fills `said` from the words' speakers.
    fn listen(&mut self) {
        self.said = self
            .kept
            .iter()
            .map(|k| k.map(|j| self.words[j].speaker))
            .collect();
        for h in &self.hunks {
            if !h.side.is_empty() {
                self.said[h.base.clone()].fill(Some(self.words[h.side.start].speaker));
            }
        }
    }

    fn uses(&self) -> BTreeSet<u32> {
        self.words.iter().filter_map(|w| w.speaker).collect()
    }

    /// The speakers who still say something they said in the base: the others are new here, even
    /// with a number someone had before ([`Transcript::new_speaker_id`] gives a freed one again).
    fn established(&self, base: &[Flat]) -> HashSet<u32> {
        self.words
            .iter()
            .zip(&self.anchor)
            .filter_map(|(w, a)| {
                w.speaker
                    .filter(|_| a.is_some_and(|i| base[i].speaker == w.speaker))
            })
            .collect()
    }

    /// Gives speakers other numbers, all at once.
    fn renumber(&mut self, to: &BTreeMap<u32, u32>) {
        let of = |x: u32| to.get(&x).copied().unwrap_or(x);
        for w in &mut self.words {
            w.speaker = w.speaker.map(of);
        }
        let names = std::mem::take(&mut self.names);
        self.names = names.into_iter().map(|(x, name)| (of(x), name)).collect();
        self.listen();
    }

    /// The speakers this side merged into another one ([`MERGED_MIN_TURNS`]): all their words
    /// that are still here are now one other speaker's.
    fn merged(&self, base: &[Flat]) -> BTreeMap<u32, u32> {
        let uses = self.uses();
        let mut turn = vec![0; base.len()];
        for i in 1..base.len() {
            turn[i] = turn[i - 1] + (base[i - 1].speaker != base[i].speaker) as usize;
        }
        let mut left: BTreeMap<u32, (BTreeSet<usize>, BTreeSet<Label>)> = BTreeMap::new();
        for (w, a) in self.words.iter().zip(&self.anchor) {
            let Some(i) = *a else { continue };
            let Some(x) = base[i].speaker else { continue };
            let (turns, to) = left.entry(x).or_default();
            turns.insert(turn[i]);
            to.insert(w.speaker);
        }
        left.into_iter()
            .filter(|(x, (turns, _))| !uses.contains(x) && turns.len() >= MERGED_MIN_TURNS)
            .filter_map(|(x, (_, to))| match to.iter().collect::<Vec<_>>()[..] {
                [Some(y)] => Some((x, *y)),
                _ => None,
            })
            .collect()
    }

    /// The change that word `j` of this side is part of.
    fn hunk(&self, j: usize) -> Option<&Hunk> {
        let i = self.hunks.partition_point(|h| h.side.end <= j);
        self.hunks.get(i).filter(|h| h.side.contains(&j))
    }

    /// Whether a sentence ends just before base word `i` on this side. `None` when this side
    /// can't tell: the word is gone, or was replaced together with the one before it.
    fn ends_before(&self, i: usize) -> Option<bool> {
        let j = self.kept[i].or_else(|| {
            let from = self.hunks.partition_point(|h| h.base.start < i);
            let here = self.hunks[from..]
                .iter()
                .take_while(|h| h.base.start == i)
                .find(|h| !h.base.is_empty() && !h.side.is_empty())?;
            Some(here.side.start)
        })?;
        Some(j > 0 && self.words[j - 1].last)
    }

    /// This side's words for the base words `span`, whose changes on this side are `hunks`.
    fn render(&self, span: &Range<usize>, hunks: &[&Hunk]) -> Vec<usize> {
        let mut out = Vec::new();
        let mut i = span.start;
        let mut hunks = hunks.iter().peekable();
        loop {
            if let Some(h) = hunks.next_if(|h| h.base.start == i) {
                out.extend(h.side.clone());
                i = h.base.end;
            } else if i < span.end {
                out.extend(self.kept[i]);
                i += 1;
            } else {
                return out;
            }
        }
    }
}

/// Whether speaker `x` of mine and `y` of theirs, new on at least one side, are one person: they
/// have the same name, or no two names and most of their words in common. The greater the value,
/// the surer.
fn same_person(x: u32, mine: &Side, y: u32, theirs: &Side) -> Option<(bool, usize)> {
    let name = |s: &Side, x: u32| {
        let name = s.names.get(&x).cloned().flatten()?;
        Some(name.trim().to_lowercase())
    };
    let says = |s: &Side, x: u32, i: usize| s.said[i] == Some(Some(x));
    let (mut m, mut t, mut both) = (0, 0, 0);
    for i in 0..mine.said.len() {
        let (a, b) = (says(mine, x, i), says(theirs, y, i));
        m += a as usize;
        t += b as usize;
        both += (a && b) as usize;
    }
    match (name(mine, x), name(theirs, y)) {
        (Some(a), Some(b)) => (a == b).then_some((true, both)),
        _ => (both * 2 > m.min(t)).then_some((false, both)),
    }
}

/// Gives the speakers who are new on a side numbers that nobody else has, in the base or on
/// either side; the same one for the same person. Returns the number each had, theirs first:
/// see [`old_numbers`].
fn separate_speakers(base: &[Flat], mine: &mut Side, theirs: &mut Side) -> Vec<(u32, u32)> {
    let (uses_m, uses_t) = (mine.uses(), theirs.uses());
    let known: BTreeSet<u32> = base.iter().filter_map(|w| w.speaker).collect();
    let top = known.iter().chain(&uses_m).chain(&uses_t).max();
    let mut next = top.copied().unwrap_or(0) + 1;
    let (old_m, old_t) = (mine.established(base), theirs.established(base));
    // New here, and not the one the other side still has under this number.
    let is_new = |x: &u32, old: &HashSet<u32>, other: &HashSet<u32>| {
        !old.contains(x) && !(other.contains(x) && same_person(*x, mine, *x, theirs).is_some())
    };
    let new_m: Vec<u32> = uses_m
        .into_iter()
        .filter(|x| is_new(x, &old_m, &old_t))
        .collect();
    let new_t: Vec<u32> = uses_t
        .into_iter()
        .filter(|x| is_new(x, &old_t, &old_m))
        .collect();
    let mut pairs = Vec::new();
    for &x in &new_m {
        for &y in &new_t {
            pairs.extend(same_person(x, mine, y, theirs).map(|sure| (sure, x, y)));
        }
    }
    pairs.sort_by_key(|p| Reverse(p.0));
    let mut same: BTreeMap<u32, u32> = BTreeMap::new();
    for (_, x, y) in pairs {
        if !same.contains_key(&x) && !same.values().any(|v| *v == y) {
            same.insert(x, y);
        }
    }
    let mut had = Vec::new();
    let mut number = |x: u32| {
        had.push((next, x));
        next += 1;
        next - 1
    };
    let to_t: BTreeMap<u32, u32> = new_t.into_iter().map(|y| (y, number(y))).collect();
    let to_m = new_m
        .into_iter()
        .map(|x| (x, same.get(&x).map_or_else(|| number(x), |y| to_t[y])))
        .collect();
    theirs.renumber(&to_t);
    mine.renumber(&to_m);
    had
}

/// The numbers of the result's new speakers (`had`: their number now and before): their own again
/// where nobody else in the result has it, else the first one never used. Theirs come first:
/// theirs is the version other devices have, and may name a speaker of meanwhile.
fn old_numbers(had: &[(u32, u32)], result: &BTreeSet<u32>) -> BTreeMap<u32, u32> {
    let temporary: BTreeSet<u32> = had.iter().map(|h| h.0).collect();
    let mut taken: BTreeSet<u32> = result.difference(&temporary).copied().collect();
    let mut unused = had.first().map_or(0, |h| h.0);
    let mut out = BTreeMap::new();
    for &(now, before) in had.iter().filter(|(now, _)| result.contains(now)) {
        let number = if taken.insert(before) {
            before
        } else {
            unused += 1;
            unused - 1
        };
        out.insert(now, number);
    }
    out
}

/// Where nobody has a speaker yet, the first words given to someone make everyone else one
/// speaker ([`Transcript::give_words`]). That isn't a change of all those words by a person, so
/// it is made in the base and on the other side too. Speakers that side did choose keep apart.
fn label_everyone(base: &mut [Flat], mine: &mut Side, theirs: &mut Side) {
    const EVERYONE: u32 = 1;
    let labelled =
        |s: &Side| s.words.iter().all(|w| w.speaker.is_some()) && s.uses().contains(&EVERYONE);
    if base.iter().any(|w| w.speaker.is_some()) || !(labelled(mine) || labelled(theirs)) {
        return;
    }
    for w in base.iter_mut() {
        w.speaker = Some(EVERYONE);
    }
    let top = mine.uses().union(&theirs.uses()).max().copied();
    let next = top.unwrap_or(EVERYONE) + 1;
    for side in [mine, theirs] {
        if labelled(side) {
            continue;
        }
        side.renumber(&BTreeMap::from([(EVERYONE, next)]));
        for w in &mut side.words {
            w.speaker = w.speaker.or(Some(EVERYONE));
        }
        side.listen();
    }
}

/// The changes of both sides, grouped where they overlap: the base words, and each side's
/// changes to them.
struct Cluster<'a> {
    base: Range<usize>,
    mine: Vec<&'a Hunk>,
    theirs: Vec<&'a Hunk>,
}

fn clusters<'a>(mine: &'a Side, theirs: &'a Side) -> Vec<Cluster<'a>> {
    let mut all: Vec<(&Hunk, bool)> = mine.hunks.iter().map(|h| (h, true)).collect();
    all.extend(theirs.hunks.iter().map(|h| (h, false)));
    all.sort_by_key(|(h, is_mine)| (h.base.start, h.base.end, !is_mine));
    let mut out: Vec<Cluster> = Vec::new();
    for (h, is_mine) in all {
        let overlaps = out.last().is_some_and(|c| {
            // Changes that only touch are both made; words added at one place are a conflict.
            h.base.start < c.base.end || (c.base.is_empty() && h.base == c.base)
        });
        if !overlaps {
            out.push(Cluster {
                base: h.base.clone(),
                mine: Vec::new(),
                theirs: Vec::new(),
            });
        }
        let c = out.last_mut().expect("one was just added");
        c.base.end = c.base.end.max(h.base.end);
        if is_mine {
            c.mine.push(h);
        } else {
            c.theirs.push(h);
        }
    }
    out
}

/// The words of the result, with their speakers and sentence ends.
fn merge_words(base: &[Flat], mine: &Side, theirs: &Side, prefer: MergeSide) -> Vec<Out> {
    let kept = |i: usize| -> Out {
        // Neither side changed it, or it would be in a cluster.
        let (m, t) = match (mine.kept[i], theirs.kept[i]) {
            (Some(m), Some(t)) => (&mine.words[m], &theirs.words[t]),
            _ => unreachable!("a changed word is in a cluster"),
        };
        Out {
            word: m.word.clone(),
            segment: m.segment,
            speaker: three(&base[i].speaker, m.speaker, t.speaker, prefer),
            last: m.last,
            base: i..i + 1,
            disputed: None,
            fresh: mine.kept[i].is_some_and(|j| j > 0 && mine.words[j - 1].last),
        }
    };
    // Word `j` of side `s`, which `other` has changed too (`both`) or not at all.
    let changed = |s: &Side, j: usize, other: &Side, s_is: MergeSide, both: bool| -> Out {
        let w = &s.words[j];
        let speaker = match s.anchor[j] {
            Some(i) => {
                let b = base[i].speaker;
                let o = other.said[i].unwrap_or(b);
                match s_is {
                    MergeSide::Mine => three(&b, w.speaker, o, prefer),
                    MergeSide::Theirs => three(&b, o, w.speaker, prefer),
                }
            }
            None => w.speaker,
        };
        Out {
            word: w.word.clone(),
            segment: w.segment,
            speaker,
            last: w.last,
            base: match s.hunk(j) {
                Some(h) => h.base.clone(),
                None => s.anchor[j].map_or(0..0, |i| i..i + 1),
            },
            disputed: both.then_some(s_is),
            fresh: j > 0 && s.words[j - 1].last,
        }
    };
    let mut out = Vec::new();
    let mut i = 0;
    for c in clusters(mine, theirs) {
        out.extend((i..c.base.start).map(kept));
        i = c.base.end;
        let side = match (c.mine.is_empty(), c.theirs.is_empty()) {
            (false, true) => MergeSide::Mine,
            (true, false) => MergeSide::Theirs,
            _ => prefer,
        };
        let both = !c.mine.is_empty() && !c.theirs.is_empty();
        match side {
            MergeSide::Mine => out.extend(
                mine.render(&c.base, &c.mine)
                    .into_iter()
                    .map(|j| changed(mine, j, theirs, side, both)),
            ),
            MergeSide::Theirs => out.extend(
                theirs
                    .render(&c.base, &c.theirs)
                    .into_iter()
                    .map(|j| changed(theirs, j, mine, side, both)),
            ),
        }
    }
    out.extend((i..base.len()).map(kept));
    end_sentences(&mut out, base, mine, theirs, prefer);
    out
}

/// Decides between which words of the result a sentence ends, three-way per gap: before the
/// second word, or before a removed word between the two. So the end stays when the word that
/// had it goes.
fn end_sentences(out: &mut [Out], base: &[Flat], mine: &Side, theirs: &Side, prefer: MergeSide) {
    // Before base word `i`, with `to` the base word that comes next in the result.
    let ends = |i: usize, to: usize, side: Option<MergeSide>| {
        let was = i > 0 && base[i - 1].last;
        let at = |s: &Side| {
            let own = (i < base.len()).then(|| s.ends_before(i)).flatten();
            // A side that removed word `i` says it at its next word.
            own.unwrap_or(was && i == to)
        };
        match side {
            Some(MergeSide::Mine) => at(mine),
            Some(MergeSide::Theirs) => at(theirs),
            None => three(&was, at(mine), at(theirs), prefer),
        }
    };
    for n in 1..out.len() {
        let (p, q) = (&out[n - 1], &out[n]);
        if p.base == q.base {
            continue; // Two words of one change.
        }
        let (from, to) = (p.base.end, q.base.start);
        let last = (from..=to).any(|i| {
            if i == from && p.base.is_empty() {
                p.last
            } else if i == to && q.base.is_empty() {
                q.fresh
            } else {
                ends(i, to, p.disputed.filter(|_| i == from))
            }
        });
        out[n - 1].last = last;
    }
}

/// Both sides' merges of speakers, without circles: where one side merged x into y and the other
/// y into x, only the preferred merge counts.
fn all_merges(preferred: BTreeMap<u32, u32>, other: BTreeMap<u32, u32>) -> BTreeMap<u32, u32> {
    let mut all = preferred;
    for (x, y) in other {
        if !all.contains_key(&x) && resolve(y, &all) != x {
            all.insert(x, y);
        }
    }
    all
}

/// Who `x` is once the merges are done.
fn resolve(mut x: u32, merges: &BTreeMap<u32, u32>) -> u32 {
    while let Some(&y) = merges.get(&x) {
        x = y;
    }
    x
}

/// Three-way for a list used as a set: what either side added is in it, what either side removed
/// is not. In the first side's order, then what the second added.
fn merge_set<T: Clone>(
    base: &[T],
    first: &[T],
    second: &[T],
    same: impl Fn(&T, &T) -> bool,
) -> Vec<T> {
    let has = |list: &[T], x: &T| list.iter().any(|y| same(x, y));
    let mut out: Vec<T> = first
        .iter()
        .filter(|x| has(second, x) || !has(base, x))
        .cloned()
        .collect();
    out.extend(
        second
            .iter()
            .filter(|x| !has(first, x) && !has(base, x))
            .cloned(),
    );
    out
}

/// The suggestions of the result: as a set, but one that a side ignored doesn't come back
/// because the other side had just found it too, and there is one per place.
fn merge_suggestions(
    out: &Transcript,
    base: &Transcript,
    mine: &Transcript,
    theirs: &Transcript,
    prefer: MergeSide,
) -> Vec<StoredSuggestion> {
    let same = |a: &StoredSuggestion, b: &StoredSuggestion| {
        (a.start - b.start).abs() < 0.005
            && a.old_text == b.old_text
            && a.new_text == b.new_text
            && a.kind == b.kind
            && a.source == b.source
    };
    let (first, second) = match prefer {
        MergeSide::Mine => (mine, theirs),
        MergeSide::Theirs => (theirs, mine),
    };
    let mut found = merge_set(
        &base.suggestions,
        &first.suggestions,
        &second.suggestions,
        same,
    );
    let ignored = |t: &Transcript, s: &StoredSuggestion| {
        let has = |t: &Transcript| {
            t.dismissed
                .iter()
                .any(|d| d.old_text == s.old_text && d.new_text == s.new_text)
        };
        has(t) && !has(base) && !t.suggestions.iter().any(|x| same(x, s))
    };
    found.retain(|s| !ignored(mine, s) && !ignored(theirs, s));
    // A word list's before the others, then the preferred side's.
    found.sort_by_key(|s| s.kind != SuggestionKind::WordList);
    let words = out.words();
    let mut places: Vec<Range<usize>> = Vec::new();
    found.retain(|s| {
        let Some(at) = out.locate(&words, s) else {
            return false;
        };
        let free = places
            .iter()
            .all(|p| p.end <= at.start || at.end <= p.start);
        if free {
            places.push(at);
        }
        free
    });
    found
}

impl Transcript {
    /// Puts the changes `mine` and `theirs` made to `base` together (see the module notes).
    /// `prefer` is the side that wins where both changed the same words, the same word's speaker
    /// or the same name. Transcripts with other segments (one was transcribed again) can't be
    /// put together: then the preferred one is the result, whole.
    pub fn merge(
        base: &Transcript,
        mine: &Transcript,
        theirs: &Transcript,
        prefer: MergeSide,
    ) -> Transcript {
        if mine == base {
            return theirs.clone();
        }
        if theirs == base || mine == theirs {
            return mine.clone();
        }
        // No edit changes a segment's number or times.
        let segments = |t: &Transcript| -> Vec<_> {
            let of = |s: &Segment| (s.id, s.start.to_bits(), s.end.to_bits());
            t.segments.iter().map(of).collect()
        };
        if segments(mine) != segments(base) || segments(theirs) != segments(base) {
            return match prefer {
                MergeSide::Mine => mine.clone(),
                MergeSide::Theirs => theirs.clone(),
            };
        }

        let mut words = flatten(base);
        let mut m = Side::new(&words, mine);
        let mut t = Side::new(&words, theirs);
        label_everyone(&mut words, &mut m, &mut t);
        let had = separate_speakers(&words, &mut m, &mut t);
        let mut merged = merge_words(&words, &m, &t, prefer);

        // A merge of two speakers also holds for what the other side gave to them meanwhile.
        let merges = match prefer {
            MergeSide::Mine => all_merges(m.merged(&words), t.merged(&words)),
            MergeSide::Theirs => all_merges(t.merged(&words), m.merged(&words)),
        };
        for w in &mut merged {
            w.speaker = w.speaker.map(|x| resolve(x, &merges));
        }

        let mut out = mine.clone();
        out.schema_version = mine.schema_version.max(theirs.schema_version);
        out.speakers = {
            let names: BTreeMap<u32, Option<String>> = base
                .speakers
                .iter()
                .map(|s| (s.id, s.name.clone()))
                .collect();
            let ids: BTreeSet<u32> = merged.iter().filter_map(|w| w.speaker).collect();
            let back = old_numbers(&had, &ids);
            let number = |id: u32| back.get(&id).copied().unwrap_or(id);
            for w in &mut merged {
                w.speaker = w.speaker.map(number);
            }
            ids.into_iter()
                .map(|id| {
                    let b = names.get(&id).cloned().flatten();
                    let of = |s: &Side| s.names.get(&id).cloned().unwrap_or_else(|| b.clone());
                    Speaker {
                        id: number(id),
                        name: three(&b, of(&m), of(&t), prefer),
                    }
                })
                .collect()
        };
        rebuild(&mut out, merged, &[mine, theirs]);

        out.suggestions = merge_suggestions(&out, base, mine, theirs, prefer);
        let mut taken = HashSet::new();
        let mut next = out.suggestions.iter().map(|s| s.id).max().unwrap_or(0) + 1;
        for s in &mut out.suggestions {
            if !taken.insert(s.id) {
                s.id = next;
                next += 1;
            }
        }
        out.suggestions.sort_by(|a, b| a.start.total_cmp(&b.start));
        out.dismissed = merge_set(
            &base.dismissed,
            &mine.dismissed,
            &theirs.dismissed,
            PartialEq::eq,
        );
        out.refresh_speakers();
        out
    }
}

/// Puts the merged words in `out`'s segments, as sentences: one ends where it did, and wherever
/// the speaker changes. A sentence that a side has with the same words is taken from it.
fn rebuild(out: &mut Transcript, words: Vec<Out>, sides: &[&Transcript]) {
    let mut segments: Vec<Vec<Sentence>> = vec![Vec::new(); out.segments.len()];
    let mut words = words.into_iter().peekable();
    let mut sentence: Vec<Word> = Vec::new();
    while let Some(w) = words.next() {
        sentence.push(w.word);
        let ends = w.last
            || words
                .peek()
                .is_none_or(|n| n.segment != w.segment || n.speaker != w.speaker);
        if ends {
            let words = std::mem::take(&mut sentence);
            let known = sides
                .iter()
                .flat_map(|t| &t.segments[w.segment].sentences)
                .find(|s| s.words == words)
                .cloned();
            let mut s = known.unwrap_or_else(|| make_sentence(words));
            s.speaker = w.speaker;
            segments[w.segment].push(s);
        }
    }
    for (segment, sentences) in out.segments.iter_mut().zip(segments) {
        segment.sentences = sentences;
    }
}

#[cfg(test)]
mod tests;
