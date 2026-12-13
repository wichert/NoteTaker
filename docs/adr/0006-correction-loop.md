# ADR 0006: Correction loop: fix once, find the same mistake, lock what a person wrote

Status: accepted (December 2026)

## Context
M5 lets a person fix the transcript. Mockup 3 ("Een fout overal verbeteren") shows the flow:
- select "fluid audio" and type "FluidAudio";
- the app finds the same mistake elsewhere in the recording, also where it was misheard differently ("flu idee", "fluïde audio");
- the person accepts or rejects each place;
- the word can be remembered for next recordings.

What a person wrote must never be changed again by anything automatic.

A stored transcript has words with times, but no engine tokens. The recording keeps its 16 kHz audio (`audio-16k.f32`). M4 already has what the search needs (ADR 0003):
- candidate spans by spelling and Dutch sound key (`vocabulary::find`);
- transducer rescoring of those spans with the Parakeet decoder and joint (`RunScoring`);
- replacing words while keeping their times (`vocabulary::replace`).

## Decision

### Locked words
- `Word.edited` marks words a person wrote or accepted. It is stored only when true, so older transcripts read unchanged.
- Nothing automatic proposes or changes an edited word: not the correction search, and not later passes (M6).
- Words are addressed by their place among all of a transcript's words: segments, then sentences, then words, the order the transcript view shows them in.

### A plain edit
- `Transcript::edit_words(first, count, text)` replaces words with what the person typed.
- If the number of words stays the same, each new word keeps the old word's times. Otherwise the new words share the old span, by length.
- The touched sentences are rebuilt with the same rules as transcription (`build_sentences`), so a typed full stop starts a new sentence. Each word keeps its speaker.
- The app selects text inside words too: the selection's words are edited, and the parts of the first and last word outside the selection stay ("audio," keeps its comma).

### Finding the same mistake: `Correction`
`Correction::new(transcript, edit, pieces, boost)` searches for `Term { text: right, alternatives: [wrong] }` with `vocabulary::find`, per segment. It skips the fixed words and every edited word.
- **Same words** (the wrong form again, case and punctuation aside) are spelling matches: proposed without scoring, and checked.
- **Words that sound alike** (as the fix or as the mistake) are scored against the audio, one `ScoreJob` per segment, the same round trip as M4.
  - The written words are tokenized with `Pieces::encode` (the model's own split for 99.5% of words, ADR 0003) for the context and the written sequence.
  - A place is proposed when the fix scores at most `BOOST` (6) below what was written; for a fix of case only, at most half that.
  - It is checked when the audio favors the fix.
- **Overlapping places:** same words win, then the better score.
- **Exceptions**, all found on FLEURS-nl:
  - **Punctuation only** ("maar," to "maar.") searches nothing. Hyphens, apostrophes and spaces between words count as spelling: "George eiland" to "George-eiland" does search.
  - **Case only** ("leiden" to "Leiden"): the same words are not a mistake elsewhere, so the audio decides, as for a word list. If an ordinary word would have to be scored at very many places ("van" to "Van"), nothing is searched.
  - **Short fixes** (3 letters or fewer) never check a place that only sounds alike: "kan" sounds like "Kan".
  - **Common words:** same words at more than 10 places and more than 0.5% of all words are proposed unchecked. It is probably an ordinary word ("dat" to "dit"). The popover can check them all at once.
- `apply(accepted)` writes the fix and the accepted places. All of them are marked edited.
- **Boost 6, not the word list's 4:** the person just said the fix occurs in this recording, and only what the audio favors is checked. On FLEURS-nl, 6 proposes more places misheard differently than 4, with no more false proposals (below).

### The app
- Each paragraph on macOS is a non-editable, selectable `NSTextView`: SwiftUI's selectable `Text` does not say what is selected.
  - A click on a sentence still plays it.
  - The context menu has "Verbeteren…". A right-click outside the selection selects the word under the pointer, without the punctuation around it. AppKit would select the whole sentence, which is a link.
  - The link items ("Open Link", "Copy Link") are removed, and the link's tooltip says "Beluisteren" instead of its address.
  - There is no keyboard shortcut: ⌘E is "Use Selection for Find".
- The popover (mockup 3):
  - "Verbeteren naar" holds the selected text.
  - While typing pauses, the search runs (about 0.5 s on a one-hour recording).
  - "Ook gevonden op N andere plekken" lists the places with a checkbox, time, context and a play button: 3 rows, then "en nog N".
  - "Onthouden in" offers the word lists, "Niet onthouden" and "Nieuwe woordenlijst". It starts at the list chosen last.
  - The buttons are "Alleen hier" and "N plekken verbeteren".
- **Remembering** adds the fix to the list, with the mistake as an alternative. The mistake is left out when the two differ in case only, so "Leiden" is never forced over the verb "leiden".
- The fix, the accepted places and the word-list change are one undo step, "Verbeteren".
- **iOS** keeps the read-only text for now. The model side (`AppModel.searchFix`, `applyFix`) is shared.

### Why rescoring, not word spotting
- CTC keyword spotting was measured in ADR 0003 and did not work for Dutch with the available models.
- Rescoring only the candidate spans, from the fp16 weights with Accelerate, costs about 0.5 s per fix on an hour of audio. No transcription is rerun.

## Results
FLEURS-nl test as one 64-minute recording: 70 fixes, each of the first wrong place of a name said at least twice (`eval/correct.py`, `eval/README.md`). Fixes of letters (47):

| Boost | Same words found | Misheard differently: proposed | checked | False proposals (checked) | Time per fix |
|---|---|---|---|---|---|
| 4 | 11 of 11, 10 checked | 12 of 29 | 6 | 104 (4) | 0.53 s |
| **6** | 11 of 11, 10 checked | **14 of 29** | 6 | 104 (4) | 0.53 s |
| 8 | 11 of 11, 10 checked | 16 of 29 | 6 | 107 (4) | 0.53 s |

- The unchecked same words are "Dat" (to "Dit"), a common word. 99 of the false proposals are its other places, all unchecked.
- The 4 checked "false" proposals are "Davy" where the reference spells the same person "Davey" or "Daveys".
- After the fix and its checked places, 80.8% of those names' places are written right, from 30.4%.
- Fixes of case only (23) find little: the audio rarely favors a capital.

## Consequences
- What a person writes stays: tests guard edited words (core, SttKit, app).
- Places misheard very differently ("weldkaart" for "Card", "operatiedragon") are not found. Remembering the fix in a word list helps the next recording, not this one.
- A fix of case only mostly stays a fix of one place.
- Search quality on real meetings needs your recordings (`eval/recordings/README.md`).
