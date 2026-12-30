use super::*;
use crate::suggestions::{DismissedSuggestion, StoredSuggestion, SuggestionKind};
use crate::transcript::tests::sentence;
use crate::{Segment, SegmentStatus};
use MergeSide::{Mine, Theirs};

/// One segment of four seconds per line; its sentences are separated by "|", each with its
/// speaker in front ("1:Dag Jan.").
fn transcript(lines: &[&str]) -> Transcript {
    let mut t = Transcript::empty(lines.len() as f64 * 4.0);
    t.segments = lines
        .iter()
        .enumerate()
        .map(|(i, line)| {
            let start = i as f64 * 4.0;
            let parts: Vec<&str> = line.split('|').collect();
            let step = 3.0 / parts.len() as f64;
            Segment {
                id: i as u64 + 1,
                start,
                end: start + 3.0,
                status: SegmentStatus::Final,
                sentences: parts
                    .iter()
                    .enumerate()
                    .map(|(n, part)| {
                        let (who, text) = part.split_once(':').unwrap();
                        let at = start + n as f64 * step;
                        let mut s = sentence(text, at, at + step);
                        s.speaker = who.parse().ok();
                        s
                    })
                    .collect(),
            }
        })
        .collect();
    t.refresh_speakers();
    t
}

/// Written as [`transcript`] reads it.
fn lines(t: &Transcript) -> Vec<String> {
    t.segments
        .iter()
        .map(|seg| {
            seg.sentences
                .iter()
                .map(|s| {
                    let who = s.speaker.map(|n| n.to_string()).unwrap_or_default();
                    format!("{who}:{}", s.text)
                })
                .collect::<Vec<_>>()
                .join("|")
        })
        .collect()
}

fn names(t: &Transcript) -> Vec<(u32, Option<&str>)> {
    t.speakers
        .iter()
        .map(|s| (s.id, s.name.as_deref()))
        .collect()
}

fn base() -> Transcript {
    transcript(&[
        "1:We gaan met fluid audio beginnen.|2:Dat is goed.",
        "1:Wie doet de notulen vandaag?",
        "3:Dat kan ik wel doen.|2:Dank je.",
        "3:Graag gedaan hoor.",
    ])
}

fn with(t: &Transcript, change: impl FnOnce(&mut Transcript)) -> Transcript {
    let mut t = t.clone();
    change(&mut t);
    t
}

/// The place of the first word written `text`.
fn at(t: &Transcript, text: &str) -> usize {
    t.words().iter().position(|w| w.text == text).unwrap()
}

/// Merges both ways round, and checks the results say the same (speaker numbers may differ).
fn merge(b: &Transcript, m: &Transcript, t: &Transcript, prefer: MergeSide) -> Transcript {
    let out = Transcript::merge(b, m, t, prefer);
    let swapped = match prefer {
        Mine => Theirs,
        Theirs => Mine,
    };
    let other = Transcript::merge(b, t, m, swapped);
    assert_same_but_numbers(&out, &other);
    out
}

fn assert_same_but_numbers(a: &Transcript, b: &Transcript) {
    let mut number: BTreeMap<u32, u32> = BTreeMap::new();
    let (x, y) = (flatten(a), flatten(b));
    assert_eq!(x.len(), y.len(), "{:?}\n{:?}", lines(a), lines(b));
    for (p, q) in x.iter().zip(&y) {
        assert_eq!((&p.word, p.segment, p.last), (&q.word, q.segment, q.last));
        assert_eq!(p.speaker.is_some(), q.speaker.is_some());
        if let (Some(p), Some(q)) = (p.speaker, q.speaker) {
            assert_eq!(*number.entry(p).or_insert(q), q);
        }
    }
    let distinct: BTreeSet<&u32> = number.values().collect();
    assert_eq!(distinct.len(), number.len(), "two speakers became one");
    for s in &a.speakers {
        let other = b.speakers.iter().find(|o| o.id == number[&s.id]).unwrap();
        assert_eq!(s.name, other.name);
    }
}

#[test]
fn one_side_unchanged_gives_the_other_exactly() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
        t.rename_speaker(1, "Anna");
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(Transcript::merge(&b, &m, &b, prefer), m);
        assert_eq!(Transcript::merge(&b, &b, &m, prefer), m);
        assert_eq!(Transcript::merge(&b, &m, &m, prefer), m);
    }
}

#[test]
fn a_fix_and_a_speaker_change_in_one_sentence_both_stay() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
    });
    let t = with(&b, |t| t.set_speaker(0.0, 0.1, 2));
    for prefer in [Mine, Theirs] {
        let out = merge(&b, &m, &t, prefer);
        assert_eq!(
            lines(&out)[0],
            "2:We gaan met FluidAudio beginnen.|2:Dat is goed."
        );
        assert!(out.words()[3].edited);
    }
}

#[test]
fn a_fix_inside_words_given_to_someone_else_goes_with_them() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
    });
    // "fluid audio beginnen." is another speaker's.
    let t = with(&b, |t| {
        t.give_words(3, 3, Some(3));
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&merge(&b, &m, &t, prefer))[0],
            "1:We gaan met|3:FluidAudio beginnen.|2:Dat is goed."
        );
    }
}

#[test]
fn fixes_of_other_words_both_stay_also_next_to_each_other() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(1, 1, "gingen");
        t.edit_words(2, 1, "samen");
    });
    let t = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&merge(&b, &m, &t, prefer))[0],
            "1:We gingen samen FluidAudio beginnen.|2:Dat is goed."
        );
    }
}

#[test]
fn of_two_fixes_of_the_same_words_the_preferred_one_stays() {
    let b = base();
    // Mine also fixed the word before: a change of its own.
    let m = with(&b, |t| {
        t.edit_words(2, 1, "samen");
        t.edit_words(3, 1, "Fluit");
    });
    let t = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
    });
    assert_eq!(
        lines(&merge(&b, &m, &t, Mine))[0],
        "1:We gaan samen Fluit audio beginnen.|2:Dat is goed."
    );
    assert_eq!(
        lines(&merge(&b, &m, &t, Theirs))[0],
        "1:We gaan samen FluidAudio beginnen.|2:Dat is goed."
    );
}

#[test]
fn the_same_fix_on_both_sides_is_made_once() {
    let b = base();
    let fix = |t: &mut Transcript| {
        t.edit_words(3, 2, "FluidAudio");
    };
    let m = with(&b, |t| {
        fix(t);
        t.rename_speaker(1, "Anna");
    });
    let t = with(&b, |t| {
        fix(t);
        t.rename_speaker(2, "Bob");
    });
    let out = merge(&b, &m, &t, Mine);
    assert_eq!(lines(&out), lines(&m));
    assert_eq!(
        names(&out),
        [(1, Some("Anna")), (2, Some("Bob")), (3, None)]
    );
}

#[test]
fn removed_words_stay_removed() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(3, 1, "");
    });
    let t = with(&b, |t| {
        t.edit_words(4, 1, "Audio");
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&merge(&b, &m, &t, prefer))[0],
            "1:We gaan met Audio beginnen.|2:Dat is goed."
        );
    }
}

#[test]
fn a_fix_across_two_segments_neither_doubles_nor_loses_words() {
    let b = base();
    // "goed." and "Wie", from the first and the second segment.
    let first = at(&b, "goed.");
    let m = with(&b, |t| {
        t.edit_words(first, 2, "goed, wie");
    });
    let t = with(&b, |t| {
        t.edit_words(first + 1, 1, "Wíe");
        t.edit_words(first + 2, 1, "maakt");
    });
    let text = |t: &Transcript| crate::suggestions::text(&t.words());
    let mine = text(&merge(&b, &m, &t, Mine));
    assert!(mine.contains("Dat is goed, wie maakt de notulen"), "{mine}");
    let theirs = text(&merge(&b, &m, &t, Theirs));
    assert!(theirs.contains("Dat is"), "{theirs}");
    assert!(theirs.contains("Wíe maakt de notulen"), "{theirs}");
    assert_eq!(
        theirs.matches("Wíe").count() + theirs.matches("wie").count(),
        1
    );
}

#[test]
fn names_merge_per_speaker() {
    let b = with(&base(), |t| t.rename_speaker(1, "Ana"));
    let m = with(&b, |t| {
        t.rename_speaker(1, "Anna");
        t.rename_speaker(2, "Bob");
    });
    let t = with(&b, |t| {
        t.rename_speaker(1, "Anne");
        t.rename_speaker(3, "Cas");
    });
    let of = |first| vec![(1, Some(first)), (2, Some("Bob")), (3, Some("Cas"))];
    assert_eq!(names(&merge(&b, &m, &t, Mine)), of("Anna"));
    assert_eq!(names(&merge(&b, &m, &t, Theirs)), of("Anne"));
}

#[test]
fn new_speakers_of_both_sides_are_two_people() {
    let b = base();
    let m = with(&b, |t| {
        let new = t.new_speaker_id();
        t.set_speaker(4.0, 4.1, new);
        t.rename_speaker(new, "Dirk");
    });
    let t = with(&b, |t| {
        let new = t.new_speaker_id();
        t.set_speaker(12.0, 12.1, new);
        t.rename_speaker(new, "Eva");
    });
    let out = merge(&b, &m, &t, Mine);
    // Theirs keeps its number: other devices have that version.
    assert_eq!(lines(&out)[1], "5:Wie doet de notulen vandaag?");
    assert_eq!(lines(&out)[3], "4:Graag gedaan hoor.");
    assert_eq!(
        names(&out),
        [
            (1, None),
            (2, None),
            (3, None),
            (4, Some("Eva")),
            (5, Some("Dirk"))
        ]
    );
}

#[test]
fn a_new_speaker_for_the_same_words_is_one_person() {
    let b = base();
    let new = |t: &mut Transcript| t.set_speaker(12.0, 12.1, 4);
    let m = with(&b, |t| {
        new(t);
        t.rename_speaker(4, "Dirk");
    });
    let t = with(&b, |t| {
        new(t);
        t.edit_words(0, 1, "Wij");
    });
    let out = merge(&b, &m, &t, Theirs);
    assert_eq!(lines(&out)[3], "4:Graag gedaan hoor.");
    assert_eq!(
        names(&out),
        [(1, None), (2, None), (3, None), (4, Some("Dirk"))]
    );
}

#[test]
fn a_number_used_again_for_someone_new_is_not_the_old_speaker() {
    let b = base();
    // Mine: 3 is really 2, and someone new, who gets the freed number, says the question.
    let m = with(&b, |t| {
        t.merge_speakers(3, 2);
        let new = t.new_speaker_id();
        assert_eq!(new, 3);
        t.set_speaker(4.0, 4.1, new);
    });
    let t = with(&b, |t| t.rename_speaker(3, "Cas"));
    let out = merge(&b, &m, &t, Mine);
    assert_eq!(lines(&out)[2], "2:Dat kan ik wel doen.|2:Dank je.");
    assert_eq!(lines(&out)[3], "2:Graag gedaan hoor.");
    // The new one, who has the number now, doesn't get the name of the old one.
    assert_eq!(names(&out), [(1, None), (2, None), (3, None)]);
}

#[test]
fn merged_speakers_take_what_the_other_side_gave_them() {
    let b = base();
    let m = with(&b, |t| t.merge_speakers(3, 2));
    let t = with(&b, |t| t.set_speaker(4.0, 4.1, 3));
    for prefer in [Mine, Theirs] {
        let out = merge(&b, &m, &t, prefer);
        assert_eq!(lines(&out)[1], "2:Wie doet de notulen vandaag?");
        assert_eq!(names(&out), [(1, None), (2, None)]);
    }
}

#[test]
fn a_single_turn_moved_is_not_a_merge() {
    let b = transcript(&["1:Dag allemaal.", "3:Hallo daar.", "1:Zullen we beginnen?"]);
    let m = with(&b, |t| t.set_speaker(4.0, 4.1, 1));
    let t = with(&b, |t| t.set_speaker(8.0, 8.1, 3));
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&merge(&b, &m, &t, prefer)),
            ["1:Dag allemaal.", "1:Hallo daar.", "3:Zullen we beginnen?"]
        );
    }
}

#[test]
fn opposite_merges_leave_one_speaker() {
    let b = base();
    let m = with(&b, |t| t.merge_speakers(3, 2));
    let t = with(&b, |t| t.merge_speakers(2, 3));
    assert_eq!(names(&merge(&b, &m, &t, Mine)), [(1, None), (2, None)]);
    assert_eq!(names(&merge(&b, &m, &t, Theirs)), [(1, None), (3, None)]);
}

#[test]
fn suggestions_and_ignored_ones_merge_as_sets() {
    let suggestion = |id, t: &Transcript, word: &str, new: &str| StoredSuggestion {
        id,
        start: t.words()[at(t, word)].start,
        old_text: word.into(),
        new_text: new.into(),
        kind: SuggestionKind::Model,
        source: None,
    };
    let b = with(&base(), |t| {
        t.suggestions = vec![
            suggestion(1, t, "notulen", "Notulist"),
            suggestion(2, t, "vandaag?", "vanavond?"),
            suggestion(3, t, "gedaan", "gedane"),
        ];
    });
    let m = with(&b, |t| {
        t.dismiss_suggestion(1);
        t.suggestions
            .push(suggestion(4, t, "beginnen.", "bezinnen."));
    });
    let t = with(&b, |t| {
        t.accept_suggestion(2);
        t.suggestions.push(suggestion(4, t, "wel", "Wel"));
    });
    let out = merge(&b, &m, &t, Mine);
    let left: Vec<&str> = out
        .suggestions
        .iter()
        .map(|s| s.old_text.as_str())
        .collect();
    assert_eq!(left, ["beginnen.", "wel", "gedaan"]);
    let ids: BTreeSet<u32> = out.suggestions.iter().map(|s| s.id).collect();
    assert_eq!(ids.len(), 3);
    assert_eq!(
        out.dismissed,
        [DismissedSuggestion {
            old_text: "notulen".into(),
            new_text: "Notulist".into()
        }]
    );
    assert!(lines(&out)[1].contains("vanavond?"));
}

#[test]
fn a_suggestion_on_words_the_other_side_fixed_goes() {
    let b = base();
    let m = with(&b, |t| {
        t.edit_words(3, 2, "FluidAudio");
    });
    let t = with(&b, |t| {
        t.suggestions = vec![StoredSuggestion {
            id: 1,
            start: t.words()[3].start,
            old_text: "fluid audio".into(),
            new_text: "Fluit audio".into(),
            kind: SuggestionKind::Model,
            source: None,
        }];
    });
    assert!(merge(&b, &m, &t, Theirs).suggestions.is_empty());
}

#[test]
fn undoing_an_older_change_keeps_what_came_after() {
    let old = base();
    let new = with(&old, |t| {
        t.edit_words(3, 2, "");
    });
    let now = with(&new, |t| {
        t.rename_speaker(2, "Bob");
        t.set_speaker(4.0, 4.1, 2);
    });
    let out = Transcript::merge(&new, &now, &old, Theirs);
    assert_eq!(lines(&out)[0], lines(&old)[0]);
    assert_eq!(lines(&out)[1], "2:Wie doet de notulen vandaag?");
    assert_eq!(names(&out), [(1, None), (2, Some("Bob")), (3, None)]);
}

#[test]
fn other_segments_give_the_preferred_one_whole() {
    let b = base();
    let m = with(&b, |t| t.rename_speaker(1, "Anna"));
    let t = with(&b, |t| {
        t.segments.pop();
    });
    assert_eq!(Transcript::merge(&b, &m, &t, Mine), m);
    assert_eq!(Transcript::merge(&b, &m, &t, Theirs), t);
}

#[test]
fn a_new_speaker_with_a_freed_number_outlives_the_other_sides_merge() {
    let b = base();
    let m = with(&b, |t| {
        t.merge_speakers(3, 2);
        t.set_speaker(4.0, 4.1, 3);
        t.rename_speaker(3, "Dirk");
    });
    let merged = with(&b, |t| t.merge_speakers(3, 2));
    let reused = with(&merged, |t| {
        t.set_speaker(0.0, 0.1, 3);
        t.rename_speaker(3, "Eva");
    });
    for prefer in [Mine, Theirs] {
        let out = merge(&b, &m, &merged, prefer);
        assert_eq!(lines(&out)[1], "3:Wie doet de notulen vandaag?");
        assert_eq!(names(&out), [(1, None), (2, None), (3, Some("Dirk"))]);
        let out = merge(&b, &m, &reused, prefer);
        assert_eq!(
            names(&out),
            [(2, None), (3, Some("Eva")), (4, Some("Dirk"))]
        );
    }
}

#[test]
fn a_new_person_with_another_number_on_each_side_is_one() {
    let b = base();
    let m = with(&b, |t| {
        t.set_speaker(4.0, 4.1, 4);
        t.rename_speaker(4, "Dirk");
    });
    let t = with(&b, |t| {
        t.set_speaker(0.0, 0.1, 4);
        t.rename_speaker(4, "Eva");
        t.set_speaker(4.0, 4.1, 5);
        t.set_speaker(12.0, 12.1, 5);
        t.rename_speaker(5, "Dirk");
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(
            names(&merge(&b, &m, &t, prefer)),
            [(2, None), (3, None), (4, Some("Eva")), (5, Some("Dirk"))]
        );
    }
}

#[test]
fn a_name_given_meanwhile_to_a_synced_new_speaker_stays() {
    let b = transcript(&[
        "1:Dat is goed.",
        "1:Wie doet het?",
        "2:Dat doe ik.",
        "3:Ja.",
    ]);
    let a = with(&b, |t| t.set_speaker(4.0, 4.1, 4));
    // Already in iCloud, from the other device, which then names the speaker.
    let t = with(&b, |t| t.set_speaker(8.0, 8.1, 4));
    let named = with(&t, |t| t.rename_speaker(4, "Eva"));
    for prefer in [Mine, Theirs] {
        let synced = Transcript::merge(&b, &a, &t, prefer);
        let out = merge(&t, &named, &synced, prefer);
        assert_eq!(lines(&out)[2], "4:Dat doe ik.");
        assert_eq!(out.speaker_label(4, "{}"), "Eva");
        assert_eq!(lines(&out)[1], "5:Wie doet het?");
    }
}

#[test]
fn a_removed_word_next_to_a_fix_is_a_change_of_its_own() {
    let b = transcript(&["1:Wij eh gaan fluid audio testen."]);
    let t = with(&b, |t| {
        t.edit_words(1, 1, "even");
    });
    let after = with(&b, |t| {
        t.edit_words(2, 1, "gingen");
        t.edit_words(1, 1, "");
    });
    let before = with(&b, |t| {
        t.edit_words(0, 1, "Zij");
        t.edit_words(1, 1, "");
    });
    assert_eq!(
        lines(&merge(&b, &after, &t, Theirs)),
        ["1:Wij even gingen fluid audio testen."]
    );
    assert_eq!(
        lines(&merge(&b, &before, &t, Theirs)),
        ["1:Zij even gaan fluid audio testen."]
    );
}

#[test]
fn a_word_written_as_two_next_to_a_removed_one_is_a_change_of_its_own() {
    let b = transcript(&["1:Wij gaan eh testen."]);
    let m = with(&b, |t| {
        t.edit_words(1, 1, "gaan nu");
        t.edit_words(3, 1, "");
    });
    let t = with(&b, |t| {
        t.edit_words(2, 1, "even");
    });
    assert_eq!(
        lines(&merge(&b, &m, &t, Theirs)),
        ["1:Wij gaan nu even testen."]
    );
}

#[test]
fn a_fix_after_a_removed_word_keeps_its_own_speaker() {
    let b = transcript(&["1:Een twee.", "2:Drie vier.", "1:Vijf."]);
    let m = with(&b, |t| {
        t.edit_words(1, 1, "");
        t.edit_words(1, 1, "Drei");
    });
    let t = with(&b, |t| t.set_speaker(4.0, 4.1, 3));
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&merge(&b, &m, &t, prefer)),
            ["1:Een", "3:Drei vier.", "1:Vijf."]
        );
    }
}

#[test]
fn a_fix_across_segments_keeps_the_words_in_order() {
    let b = transcript(&["1:Dat is goed.", "1:Wie doet de notulen?"]);
    let m = with(&b, |t| {
        t.edit_words(2, 3, "goed, wie maakt");
    });
    let t = with(&b, |t| {
        t.edit_words(3, 1, "Wíe");
    });
    for prefer in [Mine, Theirs] {
        let words = merge(&b, &m, &t, prefer).words();
        assert!(words.windows(2).all(|w| w[0].start < w[1].start));
    }
    assert_eq!(
        lines(&merge(&b, &m, &t, Theirs)),
        ["1:Dat is goed,", "1:Wíe doet de notulen?"]
    );
}

#[test]
fn the_same_word_twice_at_one_moment_is_matched_by_place() {
    let b = with(&transcript(&["1:Nou ja ja hoor."]), |t| {
        for w in &mut t.segments[0].sentences[0].words[1..3] {
            (w.start, w.end) = (1.0, 1.0);
        }
    });
    let m = with(&b, |t| {
        t.edit_words(1, 1, "nee");
    });
    let t = with(&b, |t| {
        t.edit_words(2, 1, "zeker");
    });
    for prefer in [Mine, Theirs] {
        assert_eq!(lines(&merge(&b, &m, &t, prefer)), ["1:Nou nee zeker hoor."]);
    }
}

#[test]
fn a_sentence_still_ends_when_its_last_word_goes_and_the_one_before_changes() {
    let b = transcript(&["1:We gaan beginnen nu.|1:Dat is goed."]);
    let m = with(&b, |t| {
        t.edit_words(3, 1, "");
    });
    for (text, first) in [("starten", "1:We gaan starten"), ("", "1:We gaan")] {
        let t = with(&b, |t| {
            t.edit_words(2, 1, text);
        });
        for prefer in [Mine, Theirs] {
            assert_eq!(
                lines(&merge(&b, &m, &t, prefer)),
                [format!("{first}|1:Dat is goed.")]
            );
        }
    }
    // Taking the removal back, after the fix.
    let now = with(&m, |t| {
        t.edit_words(2, 1, "starten");
    });
    assert_eq!(
        lines(&Transcript::merge(&m, &now, &b, Mine)),
        ["1:We gaan starten nu.|1:Dat is goed."]
    );
}

#[test]
fn a_fix_across_speakers_does_not_hide_a_merge() {
    let b = transcript(&[
        "1:Een twee.",
        "3:Drie vier.",
        "1:Vijf.",
        "3:Zes.",
        "2:Zeven.",
    ]);
    let m = with(&b, |t| {
        t.edit_words(1, 2, "tweedrie");
        t.merge_speakers(3, 2);
    });
    let t = with(&b, |t| t.set_speaker(8.0, 8.1, 3));
    for prefer in [Mine, Theirs] {
        assert_eq!(lines(&merge(&b, &m, &t, prefer))[2], "2:Vijf.");
    }
}

#[test]
fn a_removed_turn_and_a_moved_one_are_not_a_merge() {
    let b = transcript(&["1:Een.", "3:Uh.", "1:Vier.", "3:Hallo daar.", "2:Zeven."]);
    let m = with(&b, |t| {
        t.edit_words(1, 1, "");
        t.set_speaker(12.0, 12.1, 1);
    });
    let t = with(&b, |t| t.set_speaker(16.0, 16.1, 3));
    for prefer in [Mine, Theirs] {
        assert_eq!(lines(&merge(&b, &m, &t, prefer))[4], "3:Zeven.");
    }
}

#[test]
fn a_merge_into_a_pair_of_opposite_merges_is_followed() {
    let b = transcript(&[
        "1:Een.", "2:Twee.", "3:Drie.", "1:Vier.", "2:Vijf.", "3:Zes.", "4:Zeven.",
    ]);
    let m = with(&b, |t| {
        t.merge_speakers(1, 2);
        t.set_speaker(24.0, 24.1, 3);
    });
    let t = with(&b, |t| {
        t.merge_speakers(2, 1);
        t.merge_speakers(3, 1);
    });
    assert_eq!(names(&merge(&b, &m, &t, Mine)), [(2, None)]);
    assert_eq!(names(&merge(&b, &m, &t, Theirs)), [(1, None)]);
}

#[test]
fn first_speakers_chosen_on_both_sides_both_stay() {
    let b = transcript(&[":Dag allemaal.", ":Hallo daar.", ":Dat is goed."]);
    let m = with(&b, |t| {
        t.give_words(2, 2, None);
        t.rename_speaker(2, "Dirk");
    });
    let given = with(&b, |t| {
        t.give_words(4, 3, None);
        t.rename_speaker(2, "Eva");
    });
    // As on the iPhone: a whole paragraph, and nobody for the rest.
    let paragraph = with(&b, |t| {
        let new = t.new_speaker_id();
        t.set_speaker(8.0, 8.1, new);
        t.rename_speaker(new, "Eva");
    });
    for t in [given, paragraph] {
        for prefer in [Mine, Theirs] {
            let out = merge(&b, &m, &t, prefer);
            let who = |i: usize| {
                let id = out.segments[i].sentences[0].speaker.unwrap();
                out.speaker_label(id, "{}")
            };
            assert_eq!([who(0), who(1), who(2)], ["1", "Dirk", "Eva"]);
        }
    }
}

fn found(t: &Transcript, kind: SuggestionKind) -> StoredSuggestion {
    StoredSuggestion {
        id: 1,
        start: t.words()[3].start,
        old_text: "fluid audio".into(),
        new_text: "FluidAudio".into(),
        kind,
        source: None,
    }
}

#[test]
fn a_suggestion_both_found_and_one_ignored_stays_ignored() {
    let b = base();
    let t = with(&b, |t| {
        t.suggestions = vec![found(t, SuggestionKind::Model)]
    });
    let m = with(&t, |t| {
        t.dismiss_suggestion(1);
    });
    for prefer in [Mine, Theirs] {
        let out = merge(&b, &m, &t, prefer);
        assert!(out.suggestions.is_empty());
        assert_eq!(out.dismissed.len(), 1);
        // Undoing the ignoring still brings it back.
        let now = with(&m, |t| t.rename_speaker(1, "Anna"));
        let undone = Transcript::merge(&m, &now, &t, prefer);
        assert_eq!((undone.suggestions.len(), undone.dismissed.len()), (1, 0));
    }
}

#[test]
fn one_suggestion_per_place_the_word_lists_first() {
    let b = base();
    let m = with(&b, |t| {
        t.suggestions = vec![found(t, SuggestionKind::Model)]
    });
    let t = with(&b, |t| {
        t.suggestions = vec![found(t, SuggestionKind::WordList)]
    });
    for prefer in [Mine, Theirs] {
        let out = merge(&b, &m, &t, prefer);
        assert_eq!(out.suggestions.len(), 1);
        assert_eq!(out.suggestions[0].kind, SuggestionKind::WordList);
    }
}

#[test]
fn undoing_a_removal_gives_the_words_to_who_says_the_sentence_now() {
    let old = base();
    let new = with(&old, |t| {
        t.edit_words(3, 1, "");
    });
    let now = with(&new, |t| t.set_speaker(0.0, 0.1, 2));
    for prefer in [Mine, Theirs] {
        assert_eq!(
            lines(&Transcript::merge(&new, &now, &old, prefer))[0],
            "2:We gaan met fluid audio beginnen.|2:Dat is goed."
        );
    }
}

#[test]
fn undoing_keeps_a_later_change_to_the_same_words() {
    let old = base();
    let new = with(&old, |t| {
        t.edit_words(3, 2, "FluidAudio");
        t.edit_words(at(t, "vandaag?"), 1, "morgen?");
    });
    let now = with(&new, |t| {
        t.edit_words(at(t, "morgen?"), 1, "straks?");
    });
    let out = Transcript::merge(&new, &now, &old, Mine);
    assert_eq!(lines(&out)[0], lines(&old)[0]);
    assert_eq!(lines(&out)[1], "1:Wie doet de notulen straks?");
}

#[test]
fn a_recording_transcribed_again_is_not_put_together() {
    let b = base();
    let m = with(&b, |t| t.rename_speaker(1, "Anna"));
    let t = with(&b, |t| t.segments[1].end += 0.01);
    assert_eq!(Transcript::merge(&b, &m, &t, Mine), m);
    assert_eq!(Transcript::merge(&b, &m, &t, Theirs), t);
}

/// A small generator, so a failure is the same every run.
struct Random(u64);

impl Random {
    fn below(&mut self, n: usize) -> usize {
        self.0 = self
            .0
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        ((self.0 >> 33) as usize) % n
    }
}

/// A change to one segment, by time, so it can be made to a transcript with other changes too.
#[derive(Clone, Debug)]
enum Op {
    Edit(f64, usize, String),
    Speaker(f64, u32),
    Give(f64, usize, u32),
}

impl Op {
    fn random(r: &mut Random, t: &Transcript, segment: usize) -> Op {
        let words = flatten(t);
        let own: Vec<&Flat> = words.iter().filter(|w| w.segment == segment).collect();
        let i = r.below(own.len());
        let count = 1 + r.below((own.len() - i).min(3));
        let who = 1 + r.below(3) as u32;
        match r.below(4) {
            0 => Op::Edit(own[i].word.start, count, String::new()),
            1 => {
                let new: Vec<String> = (0..1 + r.below(3))
                    .map(|_| format!("w{}{}", r.below(100), ["", "", "."][r.below(3)]))
                    .collect();
                Op::Edit(own[i].word.start, count, new.join(" "))
            }
            2 => Op::Speaker(t.segments[segment].sentences[0].start, who),
            _ => Op::Give(own[i].word.start, count, who),
        }
    }

    fn apply(&self, t: &mut Transcript) {
        let place = |t: &Transcript, start: f64| t.words().iter().position(|w| w.start == start);
        match self {
            Op::Edit(start, count, text) => {
                let i = place(t, *start).unwrap();
                t.edit_words(i, *count, text);
            }
            Op::Speaker(start, who) => t.set_speaker(*start, *start, *who),
            Op::Give(start, count, who) => {
                let i = place(t, *start).unwrap();
                t.give_words(i, *count, Some(*who));
            }
        }
    }
}

/// Twelve segments of two sentences, by three speakers.
fn long() -> Transcript {
    let lines: Vec<String> = (0..12)
        .map(|i| {
            format!(
                "{}:a{i} b{i} c{i} d{i} e{i}.|{}:f{i} g{i} h{i} i{i}.",
                1 + i % 3,
                1 + (i + 1) % 3
            )
        })
        .collect();
    transcript(&lines.iter().map(String::as_str).collect::<Vec<_>>())
}

#[test]
fn random_changes_in_other_places_merge_as_if_made_one_after_another() {
    let b = long();
    for seed in 0..300 {
        let mut r = Random(seed);
        let (mut m, mut t) = (b.clone(), b.clone());
        // Mine changes even segments, theirs odd ones: neighbours, never the same.
        for n in 0..1 + r.below(4) {
            Op::random(&mut r, &m, (n * 4) % 12).apply(&mut m);
        }
        let mut theirs = Vec::new();
        for n in 0..1 + r.below(4) {
            let op = Op::random(&mut r, &t, (n * 4 + 1) % 12);
            op.apply(&mut t);
            theirs.push(op);
        }
        m.rename_speaker(1, "Anna");
        t.rename_speaker(2, "Bob");
        let expected = with(&m, |e| {
            for op in &theirs {
                op.apply(e);
            }
            e.rename_speaker(2, "Bob");
        });
        for prefer in [Mine, Theirs] {
            let out = merge(&b, &m, &t, prefer);
            assert_eq!(out, expected, "seed {seed}: {theirs:?}");
        }
    }
}

#[test]
fn random_changes_anywhere_keep_every_word_neither_side_touched() {
    let b = long();
    for seed in 0..300 {
        let mut r = Random(seed + 10_000);
        let (mut m, mut t) = (b.clone(), b.clone());
        for side in [&mut m, &mut t] {
            for _ in 0..1 + r.below(5) {
                // Few segments, so the changes often meet.
                let segment = r.below(3);
                if side.segments[segment].sentences.is_empty() {
                    continue;
                }
                if r.below(4) == 0 {
                    // A fix that may run into the next segment.
                    let first = r.below(side.word_count() as usize - 4);
                    let count = 1 + r.below(4);
                    let text = ["x", "x y", "x y. z", ""][r.below(4)];
                    side.edit_words(first, count, text);
                    continue;
                }
                Op::random(&mut r, side, segment).apply(side);
            }
        }
        for prefer in [Mine, Theirs] {
            let out = merge(&b, &m, &t, prefer);
            let has = |t: &Transcript, w: &Word| t.words().iter().any(|x| key(x) == key(w));
            for w in b.words() {
                if has(&m, &w) && has(&t, &w) {
                    assert!(has(&out, &w), "seed {seed}: lost {}", w.text);
                }
            }
            let words = out.words();
            // Nothing doubled, everything in time order, and nothing made up.
            assert!(
                words.windows(2).all(|w| w[0].start < w[1].start),
                "seed {seed}"
            );
            for w in &words {
                assert!(has(&m, w) || has(&t, w), "seed {seed}: {} is new", w.text);
            }
            // And the preferred side's own changes are all there.
            let preferred = if prefer == Mine { &m } else { &t };
            for w in preferred.words().iter().filter(|w| w.edited) {
                assert!(
                    has(&out, w),
                    "seed {seed}: the preferred {} is gone",
                    w.text
                );
            }
        }
    }
}

/// Every word is changed on at most one side, but the changes are next to each other, and some
/// remove the word: the result is as if they were made one after another.
#[test]
fn random_changes_of_neighbouring_words_merge_as_if_made_one_after_another() {
    let b = transcript(&["1:a b c d.|1:e f g.|1:h i.", "1:j k l.|1:m n o p."]);
    let starts: Vec<f64> = b.words().iter().map(|w| w.start).collect();
    for seed in 0..1000 {
        let mut r = Random(seed + 20_000);
        let mut edits: [Vec<(f64, String)>; 2] = [Vec::new(), Vec::new()];
        for (i, start) in starts.iter().enumerate() {
            let side = r.below(4);
            if side < 2 {
                let text = [String::new(), format!("w{i}"), format!("v{i} w{i}")];
                edits[side].push((*start, text[r.below(3)].clone()));
            }
        }
        let make = |t: &mut Transcript, edits: &[(f64, String)]| {
            for (start, text) in edits {
                let words = t.words();
                let i = words.iter().position(|w| w.start == *start).unwrap();
                t.edit_words(i, 1, text);
            }
        };
        let m = with(&b, |t| make(t, &edits[0]));
        let t = with(&b, |t| make(t, &edits[1]));
        let expected = with(&m, |t| make(t, &edits[1]));
        for prefer in [Mine, Theirs] {
            let out = merge(&b, &m, &t, prefer);
            assert_eq!(lines(&out), lines(&expected), "seed {seed}: {edits:?}");
        }
        // The other device takes the result in: nothing more to change.
        let out = Transcript::merge(&b, &m, &t, Mine);
        assert_eq!(Transcript::merge(&t, &t, &out, Theirs), out);
        // Undoing all of mine's changes leaves theirs, whatever came first. Not covered: words
        // whose neighbours on both sides are gone since. Those stay away.
        let gone = |side: usize, i: usize| {
            edits[side]
                .iter()
                .any(|(at, text)| *at == starts[i] && text.is_empty())
        };
        let between = (0..starts.len()).filter(|&i| gone(0, i)).any(|i| {
            let before = (0..i).rev().find(|&k| !gone(0, k));
            let after = (i + 1..starts.len()).find(|&k| !gone(0, k));
            before.is_some_and(|k| gone(1, k)) && after.is_some_and(|k| gone(1, k))
        });
        if between {
            continue;
        }
        let undone = Transcript::merge(&m, &expected, &b, Mine);
        let words = |t: &Transcript| t.words().into_iter().map(|w| w.text).collect::<Vec<_>>();
        assert_eq!(words(&undone), words(&t), "seed {seed}: {edits:?}");
    }
}
