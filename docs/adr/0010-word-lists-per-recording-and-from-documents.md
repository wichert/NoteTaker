# ADR 0010: Contexts, word lists that change, and words from a meeting's documents

Status: proposed (draft, December 2026)

## Context
Word lists (ADR 0003, M4) work, but how they are used is not visible, and filling them is all handwork.

**How they are used today:**
- Every list whose switch "Gebruiken bij nieuwe opnames" is on applies to every new recording and import. `WordList.terms(inUse:)` merges them into one list: each word once, alternatives combined.
- That merged list is copied into `Recording.wordList` when the recording or import starts. It is the truth for that recording: resume, the final pass and suggestions all read it.
- The core uses it in the final pass only (`vocabulary::find`, then `RunScoring`). Live text is unchanged.
- Suggestions (ADR 0007) list it to the language model and use its spellings for names written two ways.
- A fix can add its word to a list (`FixView`, "Onthouden in").

**What's missing:**
- **No grouping.** To keep one client's names out of another client's meeting, a person has to switch lists off and on in the library beforehand. Nothing shows which words a recording got.
- **No changes once started.** A list changed during or after a recording does nothing for it.
- **Documents.** Meetings often come with an agenda, papers to discuss, a presentation or an invitation. They hold exactly the words speech recognition gets wrong: people's names, organizations, projects, abbreviations, jargon. Today a person would have to type them over.

**What M4 measured, and why it matters here.** Extra words are cheap. On FLEURS-nl (64 min), 207 names that were never said, on top of the 273 right ones:
- left the share of names written right the same (73.3%);
- wrote 1 more word where it wasn't said (6 instead of 5);
- slowed the final pass from 40× to 36× real time.

So a list taken from documents may be broad. Getting the right words in matters more than keeping wrong ones out.

## Decision (proposed)

### 1. Contexts
A **context** groups recordings: a client, a project, a recurring meeting. It has one word list and a language (below). Other settings may follow.
- Every recording belongs to exactly one context.
- **There is always at least one context.** When there is none (a new library, after migration, or after the last one is deleted), "Algemeen" is made and used. People make more as they need them.
- **A recording has at most two word lists:**
  - its context's list, shared by all recordings in the context;
  - its own list: words for this recording only, typed by a person or taken from its documents (section 4).
- The core gets the two merged: each word once, alternatives combined (as `WordList.terms(inUse:)` does now).
- **The library groups recordings by context.** The sidebar shows the contexts with their recordings. A context's page shows:
  - its name and language;
  - its word list, with "Zoeken in alle opnames" (section 2);
  - the words suggested for its list (section 5).

  Standalone word lists and their "in use" switch go away.
- **New recordings go into the current context:** the one selected in the library (or the selected recording's), else the one used last. The recording screen shows it, and it can be changed there.
- **Moving a recording** to another context changes its context list. That is a change after the recording (section 2).
- **Fixes.** "Onthouden in" offers "Deze opname", the recording's context, and "Niet onthouden". The last choice is remembered, as now.

**Deleting a context deletes its recordings.**
- "Context verwijderen…" always asks first, and says what goes: "„Zuidrand” verwijderen? De 12 opnames in deze context gaan naar de prullenmand. De woordenlijst van Zuidrand wordt verwijderd." The buttons are "Annuleren" and "12 opnames verwijderen", which names the number so nobody throws recordings away by accident. A context without recordings gets "Verwijderen".
- The recordings go to the Trash, as a deleted recording does now (`RecordingStore.delete`). The context and its word list are gone.
- It isn't offered while a recording in the context is being recorded. An import in it is stopped first, as for a deleted recording.
- Deleting the last context leaves none, so a new, empty "Algemeen" is made.

**Language.** A context has a language: "Nederlands" (the default) or "Engels". "Algemeen" and the contexts made by migration are Dutch.
- **A recording takes its context's language when it starts.** It's kept in `recording.json`, like its words, so the recording stays in the language it was made in:
  - changing a context's language applies to new recordings only;
  - moving a recording to a context with another language doesn't change it either;
  - its searches later on (section 2, suggestions, fixes) use its own language.
- **It doesn't change the speech model.** Parakeet v3 recognizes Dutch and English without being told. FluidAudio's `language` hint only limits the alphabet, so Dutch and English decode the same (`TokenLanguageFilter`).
- **It goes to the core** as `CoreConfig::language`, with Dutch as the default, so the parity reference stays. It steers the parts that are Dutch now:
  - the sound key (`vocabulary::sound`: ch/g, ij/ei, z/s…) for word lists and fixes. English needs a key of its own;
  - the suggestions' instructions (`suggestions::INSTRUCTIONS`), and the name rule's second key that reads "c" as "k";
  - whether the on-device model can be used: `FoundationLanguageModel.isAvailable` checks support for the recording's language, not always Dutch;
  - the rules for finding words in documents (section 4): name particles and common words per language;
  - the thresholds for suggestions and fixes (`MIN_SOUND`, `MIN_GAIN`), set on Dutch. Measure them on English, and give English its own values if they differ.
- **It doesn't change the app's own language,** which follows the Mac (String Catalogs), or the labels in an export.
- **Trade-off:** a recording can't have another language than its context. An English meeting in a Dutch context needs an English context.

**Storage.**
- `contexts.json` replaces `word-lists.json`. Each context has an id, a name, a language, its words (`WordListTerm`) and its dismissed word suggestions. Written atomically, like the rest.
  - A word has an optional `added`: when it came on the list, left out for words from before this was kept. It is only for showing the list by date; the stored order is the list's own, and showing it in another order never changes it.
- `recording.json` gets, all left out when empty:
  - `contextId`;
  - `language`, left out for Dutch, so older files read as Dutch;
  - `words`: the recording's own list. Each word has an optional `source`: the name of the document it came from;
  - `applied`: the merged words the transcript is up to date with (see section 2). Today's `wordList` is read as `applied`, so older files keep their meaning.
  - `spoken`: words of the recording's own list, or from fixes, that occur in its transcript (section 5).

**Migration**, once, when `word-lists.json` is found:
- "Algemeen" gets the merged words of the lists that were switched on. It is the default context.
- Each list that was switched off becomes a context of its own, with its name and words, and no recordings.
- Every recording goes into "Algemeen". Its `wordList` stays as `applied`, and its own list is empty.
  - **Trade-off:** words of "Algemeen" that a recording never had (added to a list after it was made) are searched for when it's next opened, and may give suggestions. That's the rule for every context (section 2), so it's kept.
- `word-lists.json` is renamed to `word-lists.migrated.json` only after `contexts.json` is saved.

### 2. When a word list changes: before, during and after a recording
**One rule for both lists.** What a recording gets is its context's list merged with its own: the merged list. When it changes, what happens depends on where the recording is, not on which list changed or why. The change can be a word typed in, words from a document, a moved recording, an accepted context suggestion, or the calendar.

| The recording is… | Words added or changed | Words removed |
|---|---|---|
| **not started yet** (the sheet) | used from the start | not used |
| **being recorded or imported** | used from the next utterance; the part before is searched at the end, as suggestions | not used from the next utterance; text already written stays |
| **finished** | searched for in the transcript, as suggestions | nothing changes in the text |

- **A changed word** (another spelling, a new "ook gezegd als") counts as added. A new spelling also counts as the old one removed.
- **Removing never changes text.** A word that is already written was written because the audio favored it.
- **Edited words are never touched** (ADR 0006). Dismissed suggestions stay dismissed (ADR 0007).

**Before the start.** Every recording has a context; preparing one means checking which, and giving it words and documents of its own before it starts. The sheet "Opname voorbereiden" (⌥⌘R; "Vergadering voorbereiden" ⌥⇧⌘R, "Import voorbereiden" ⌥⌘I; section 7) shows:
- the context, which can be changed, and its language;
- the context's words and the recording's own words, where words can be added;
- "Stukken toevoegen…" (also by dropping files on the sheet).

The fast way stays: "Opnemen", "Vergadering opnemen" and dropping a file start at once, in the current context, with no words of their own. Words found in a document while the sheet is open appear as they are found. If the recording starts before they are all found, the rest arrive during the recording.

**During a recording or import.**
- The recording screen has "Woorden…" (⌘E, the same sheet) and "Stukken toevoegen…", and takes dropped documents. The context's list may also change elsewhere in the app meanwhile.
- **New core input:** `Core::set_vocabulary(terms)` replaces the list. It applies to final results the core handles after the call; scoring already asked for keeps the old list.
- **The core records, for each word added,** the first segment it applied to.
- **Resume and the journal.** `Checkpoint` gets `vocabulary`: the list in use and these first segments. It has a serde default, so older journals read the same and mean "the config's list".
  - If the app stops between a change and the next checkpoint, resume starts with the older list. The change is in `recording.json` (own list) or `contexts.json` already, so the host compares and calls `set_vocabulary` right after resume. The segments done again after the checkpoint then get the new list.
  - A new test, `resume_with_a_changed_word_list_matches_an_uninterrupted_run`, changes the list midway. It sits next to `resume_with_a_word_list_matches_an_uninterrupted_run`.
- **At the end,** each word added midway is searched for in the segments before its first segment, as after a recording. This runs with the suggestions after every recording (`AppModel.findSuggestions`).
- The host passes changes as they are saved. The core takes whatever list it has when a final result comes in, so typing several words in a row needs no batching.

**After a recording.**
- The words that are in the merged list but not in `applied`, or changed since, are searched for in the transcript. Then `applied` becomes the merged list.
  - **Own list:** searched at once.
  - **Context list:** a context may hold many hours of recordings. Each one is brought up to date when it's next opened or moved, in the background.
  - A few new words cost little per recording. Searching only when a recording is opened keeps a change to a context instant, and spends nothing on recordings nobody opens again.
  - **"Zoeken in alle opnames"** on the context's page does them all now, for after a big change to the list. It runs in the background, one recording at a time, with the suggestions' queue (`suggestionQueue`). The page shows how far it is ("12 van 40 opnames doorzocht"), and it can be stopped. A recording that is already up to date is skipped.
- **The search exists already.** `Correction` (ADR 0006) re-splits a finished transcript into the model's pieces (`corrections::tokenize`) and runs `vocabulary::find` and `ScoreJob`s for one term. A `WordListSearch` does the same for many words over all segments, or over the segments before a given one (for words added during a recording):
  - spelling and alternative fixes need no score;
  - sound-alike and case-only fixes are scored with the final pass's rule (within 4, or 2 for case only).
- **What it finds becomes suggestions**, not silent changes: the person may have read the text already. They go into `Transcript.suggestions` with a new `SuggestionKind::WordList`.
  - The card says where the word comes from: "staat in agenda.pdf", "staat in de woordenlijst van Zuidrand", "woord van deze opname".
  - `SuggestionsView` gets "Alles overnemen uit woordenlijsten", since a list of names can give many suggestions at once. It takes only this kind, not the language model's suggestions.

### 3. Reading documents (host)
SttKit gets `DocumentText`: a file in, plain text out, with line breaks kept (headings, bullets and agenda items each on a line of their own).

| Kind | How |
|---|---|
| PDF | PDFKit (`PDFDocument.string`) |
| Scanned PDF, image | Vision text recognition (`RecognizeTextRequest`, Dutch), for pages without text |
| Word (.docx) | A zip of XML: the `<w:t>` text of the main part (`word/document.xml`), a line per paragraph; no headers, footers, notes, comments or deleted text |
| OpenDocument text (.odt) | A zip of XML: the paragraphs and headings of `content.xml`, with the same left out |
| RTF | `NSAttributedString` (`rtf`; `rtfd` on the Mac only) |
| HTML | As text, without its tags (`HTMLText`) |
| PowerPoint (.pptx) | A zip of XML: the `<a:t>` text of `ppt/slides/slide*.xml` and the notes |
| Plain text, Markdown, e-mail (.eml) | As text; for e-mail the subject, the names in From/To/Cc and the body |
| Keynote, Pages | Not in this step |

- Everything is read on the Mac. Nothing leaves it.
- A document that can't be read is named ("Kon notulen.key niet lezen"). It never stops a recording.
- **Only the words are kept.** The document is not copied, and its text is not stored: it lives in memory while the words are found. The document's file name is kept as the `source` of its words. It is shown on suggestions, and lets a document's words be removed together.

### 4. Finding the words: rules in the core, and the on-device model where there is one
Documents can be added to a recording (its own list) or to a context (its list: a project plan, a list of members). The words are found the same way.

**Why not only a model.** A spike gave Apple's on-device model (Foundation Models, guided generation into a list of strings, greedy) a made-up Dutch agenda of 250 words. It had attendees, organizations, a project, procedures and abbreviations.
- **It found almost everything:**
  - all five people with their particles ("Marieke van der Steen", "Fatima el Amrani");
  - "Rijkswaterstaat" and "Waterschap Hoogheemraadschap De Stichtse Rijnlanden";
  - "AERIUS-berekening", "SPUK-aanvraag", "Tracébesluit", "A27", "RIVM", "DSO-koppeling", "Omgevingswet-API";
  - lowercase jargon such as "bruidsschat".
- **It also gave:**
  - an ordinary word ("vergadering");
  - a document number ("stuk 2024-117");
  - names with words around them ("de Commissie m.e.r.", "bewonersavond Schonauwen", "aansluiting Houten-Noord");
  - one phrase that isn't in the text as written ("planning bestemmingsplan naar omgevingsplan", lowercased).
- **It missed** "omgevingsplanactiviteit", and the surname used alone ("Van der Steen").
- **It took 9.7 s** for those 250 words (M1 Max). A long document takes minutes.
- **It isn't on every Mac:** it needs Apple Intelligence with Dutch, and the web app has none.
- **It doesn't know which words Parakeet already writes right.** Only the ASR model's own tokenizer knows that.

**Other options, rejected:**
- Apple's name tagging (`NLTagger`, `.nameType`) has no Dutch: `availableTagSchemes(for: .word, language: .dutch)` doesn't list it.
- A cloud model would be better, but documents for meetings are often confidential, and the app works on the Mac alone.

**Decision: rules first, the model adds to them, the core decides.** This is the pattern of ADR 0007.

**The rules** are a new pure function in the core, `glossary::terms_from_text(text, pieces) -> Vec<FoundTerm>`. Every host shares them, and they are instant. A `FoundTerm` has its text, how often it occurs and why it was taken.
- **Names inside sentences:** capitalized words that don't start a line or sentence.
- **Names of several words:** runs of capitalized words, with Dutch particles between them ("Jan van der Berg", "Raad van State"), up to four words, since `vocabulary::find` looks at spans of at most four words.
  - Also the surname with its particle on its own ("Van der Berg"), since people are often called by it. To be measured: it may cost more than it gains.
- **Shapes:** capitals inside a word (FluidAudio), abbreviations of two to six capitals (KPI, WOZ), words with digits or hyphens (Q3-plan, A27, AERIUS-berekening).
- **Capitalized at the start of a line or sentence:** taken only if the word also appears capitalized inside a sentence elsewhere, or if the model doesn't know it (next point). Agenda items and slide titles start with a capital, so the capital alone says little there.
- **Words Parakeet doesn't know:** `Pieces::encode` splits a word the way the model's tokenizer does.
  - A word in one or two pieces is one the model knows well and writes right without help. It's left out, unless it's a name by the rules above.
  - A long word cut into many short pieces is probably jargon the model hasn't seen ("omgevingsplanactiviteit"). It's taken even when not capitalized.
  - The threshold (pieces per letter) is set by measurement.
- **Left out:** numbers, dates, amounts, document numbers, e-mail addresses and links; words shorter than three letters; a short list of very common Dutch words that are also names ("Van", "De", "Mei").
  - Links, mail addresses and file names are taken out of the text first (`links.rs`), so their pieces are left out too, for the rules and for the model. What can't be told from a name stays: "Booking.com" inside a sentence, or a capitalized word right before a file name ("stuurt Marieke Begroting 2024.xlsx").

**The model**, where it runs:
- The core asks for it with an `LlmJob` (ADR 0007's work item, with its own instructions and answer shape), in blocks of about 350 words.
- It runs in the background, after the rules. Its words come in later: in the sheet, or as a change during or after the recording (section 2).
- **The core checks every word it gives:**
  - it must be in the text as written, case included, and not only in a link or file name;
  - at most four words;
  - leading lowercase words are cut off ("de Commissie m.e.r." → "Commissie m.e.r.", "bewonersavond Schonauwen" → "Schonauwen");
  - no numbers or document numbers;
  - not a word Parakeet knows well (the pieces rule), unless it's capitalized inside a sentence.
- What's left is added to the rules' words.

**Ranking and limit:**
- Ranked by kind (several-word names, then names, then the rest), then by how often a word occurs, with a bonus for words in headings and agenda items.
- At most 300 words from documents per recording. With the context's list that stays near the 480 words M4 measured at 36× real time.
- `MAX_CANDIDATES` (64 per utterance) may cut off the right word when lists get long. Measure it; if it does, rank candidates by how close they sound before cutting.

**No alternatives.** A document says how a word is written, not how it's said. The fix loop adds "ook gezegd als" over time, as today.

**In the sheet,** under each document, "34 woorden gevonden" opens a list with a checkbox per word. All are ticked by default, since extra words are cheap.

### 5. Suggesting words for a context's word list
Every recording is in a context, so nothing is suggested about contexts themselves. What is suggested is words: a word that keeps coming up in one context belongs on that context's list.
- **A word counts for a recording when it's said there.** It must be written in the transcript, from the recording's own list or by a person's fix (`AppModel.worthRemembering` decides which fixes count).
  - A word that is only on the list doesn't count: a document's words that nobody said don't count.
  - A word already on the context's list doesn't count.
  - These words are kept in `Recording.spoken`, updated after the final pass, after accepted suggestions and after fixes. That way counting needs no transcripts read.
- **When a word is said in two or more recordings of the same context**, it's suggested for the context's list:
  - on the context's page;
  - after a recording, next to its suggestions: "„Wijnholds” komt voor in 3 opnames van Zuidrand. Toevoegen aan de woordenlijst van Zuidrand?", with "Toevoegen" and "Negeren".
- Its alternatives come along: those of the recordings' own lists, and the spellings the fixes replaced.
- "Toevoegen" is a change to the context's list after the recordings (section 2).
- "Negeren" is kept in the context, so it isn't suggested again.

### 6. The calendar, as a setting (off by default)
- **The app's first settings window,** "Instellingen…" (⌘,), the usual place on a Mac. It has the option "Agenda gebruiken". It's off by default, with the explanation: "Notulist leest de titel, de beschrijving en de namen van de deelnemers van de afspraak die nu bezig is. Die woorden worden alleen voor deze opname gebruikt."
- **Permission is asked when the switch is turned on** (EventKit full access to events; write-only access can't read).
  - If it's refused, the switch goes back off, with a note on where to allow it (System Settings › Privacy & Security › Calendars).
  - `NSCalendarsFullAccessUsageDescription` goes in `Info.plist` and `InfoPlist.xcstrings`, and `scripts/check-release.sh` checks it.
  - The hardened runtime needs the entitlement `com.apple.security.personal-information.calendars` (next to the microphone's, ADR 0008); `scripts/check-release.sh` checks it too.
- **When it's on,** every recording (and the sheet "Opname voorbereiden") looks for the event that is happening now, or starts within 10 minutes. If there is one, it's read like a document named after the event ("Uitnodiging: Stuurgroep Zuidrand"):
  - its title, its notes and the attendees' names go through section 4;
  - the words go on the recording's own list.
- Nothing else is read from the calendar. Nothing is stored apart from the words and the event's title as their source.
- **Changed by ADR 0011:** this first applied to "Vergadering opnemen" only, as "Agenda gebruiken bij vergaderingen". An iPhone has no meeting recording but lies on the table at a meeting, so it applies to every recording, on every device.
- The attendees' names could later help to name speakers (ADR 0005).

### 7. Where it is, and the keys
Mockups 6–14 in `docs/design/mockups-contexts.html`. They go into `mockups.html` when this is accepted; mockup 1's "Woordenlijsten" in the sidebar is replaced then.
- **Starting stays one click.** The toolbar's "Opnemen", "Vergadering opnemen" and "Importeren" become pull-down buttons (SwiftUI `Menu` with `primaryAction`):
  - a click does what it does now, in the current context; the help text names it ("Een gesprek opnemen in Zuidrand");
  - the arrow offers the second way, "Opname voorbereiden…", "Vergadering voorbereiden…" or "Import voorbereiden…", which opens the sheet first. For import, the files are chosen first, then the sheet opens.
- **One sheet everywhere**, with the context, the words and the documents:
  - before the start it's "Opname voorbereiden" (or "Vergadering voorbereiden", "Import voorbereiden"), and its button says "Opnemen", "Vergadering opnemen" or "Importeren";
  - during and after a recording it's "Woorden en stukken" (⌘E, "Woorden…"), and its button says "Klaar". Below the buttons, it says what happens to new words: used from now on during a recording, "in het verslag gezocht" after it.
- **During a recording,** a row under Pause and Stop, like the meeting tip: the context (a pop-up, so it can be changed), how many words are used, "Stukken toevoegen…" and "Woorden…". A short note confirms words from a document dropped on the screen. Pause and Stop stay on their own.
- **After a recording,** the context chip next to the date opens the sheet, and so does "Woorden…" beside it.
- **A context's page** has its name, language, word suggestions, its list, "Stukken toevoegen…" and "Zoeken in alle opnames". While that search runs, the page shows its progress and "Stoppen".
- **Deleting a context** is in its context menu in the sidebar and under ⌫, always with the confirmation of section 1.
- **Dropping a file** on the library imports at once into the current context; dropped on a context in the sidebar, into that context.
- **The menu bar's Archief menu** has every item, so every key can be found there.

| Key | What | Where |
|---|---|---|
| ⌘R | Opnemen, at once, in the current context | everywhere (as now) |
| ⌥⌘R | Opname voorbereiden… | everywhere |
| ⇧⌘R | Vergadering opnemen, at once | everywhere (as now) |
| ⌥⇧⌘R | Vergadering voorbereiden… | everywhere |
| ⌘I | Importeren…: choose files, start at once | everywhere (as now) |
| ⌥⌘I | Import voorbereiden…: choose files, then the sheet | everywhere |
| ⌘E | Woorden… (the sheet "Woorden en stukken") | during a recording or import, and for the selected recording |
| ⌘. | Stoppen | during a recording (as now) |
| ⇧⌘N | Nieuwe context | everywhere |
| ⌫ | Delete the selected recording or context (always asks) | the sidebar |
| ⌘, | Instellingen | everywhere |

- **⌥ means "prepare first".** On a Mac, ⌥ often turns an action into its fuller version. So ⌘R and ⌥⌘R belong together, and the keys people know now don't change.
- **⌘E** is "use selection for find" in other apps. A transcript has no find bar in Notulist, so nothing is lost.
- **⇧⌘N** is "New Folder" in the Finder, which a context resembles. ⌘N stays free.
- **"Stukken toevoegen…" has no key:** it's in the sheet and on the recording screen, and dropping works everywhere.

## Evaluation
**Recordings with documents.** FLEURS has no documents, so we need another corpus. Candidates, all public and Dutch:
- **Tweede Kamer debates:** audio from Debat Direct, the agenda and papers (Kamerstukken), and the official record (Handelingen) as the reference text. The Handelingen are edited, not verbatim, so for WER we align on a selection; for names we look only at whether they're written right.
- **Municipal council meetings:** audio, agenda and papers, with minutes. Often with council members' names and local place names.
- **Our own meetings with an agenda:** private, never in the repository; for a check by hand only.

Check each source's terms of use before anything goes into `eval/data/`.

**Tools:**
- `apple-eval terms FILE… [--model]`: runs `DocumentText` and `terms_from_text`, with or without the model. It writes a word list file in `WordList.parse` format. The existing `apple-eval … --vocabulary FILE` and `eval/vocab.py hits` then measure the effect, unchanged.
- `eval/vocab.py coverage`: of the names in the reference that are written wrong without a list, how many the documents contain (the most this can gain), and how many of those each way of finding words gets.

**Runs, per meeting:**

| List | What it shows |
|---|---|
| none | today |
| from the documents, rules | the gain everywhere |
| from the documents, model | what the model finds alone |
| from the documents, both | the gain with Apple Intelligence |
| names from the reference text | the most a list can do (like M4's 273) |
| from another meeting's documents | what wrong documents cost |

**Changes during a recording:** `apple-eval live --vocabulary FILE --vocabulary-at SECONDS` starts with no list and sets it midway. The text after that point should match an import with the list. Before it, the search at the end should give suggestions for the words that a list from the start would have written.

**English.** `eval/fetch-fleurs.sh` gets the Dutch test set only; it also needs FLEURS `en_us`. On it, with the language set to English, the runs we have for Dutch:
- WER, as a check that nothing else changed (the speech model is the same);
- word lists (`--vocabulary`, `eval/vocab.py hits`) with the English sound key;
- fixes (`apple-eval correct`) and suggestions (`apple-eval suggest`), to set English's thresholds.

**Goals before this is accepted:**
- most of the names in the documents found (recall matters more than precision);
- names written right clearly up from "none", towards the reference list;
- words written where they weren't said: no more than M4's distractor run, per hour;
- the final pass stays above 30× real time.

## Consequences
- **The core:**
  - a new pure module (`glossary.rs`), `Core::set_vocabulary`, `Checkpoint.vocabulary`, and `WordListSearch` (from `Correction`);
  - `CoreConfig::language`, with an English sound key, English instructions for suggestions, and English rules for finding words;
  - `CoreConfig` defaults don't change (Dutch, no word list), so the parity reference (88 segments, 907 words) stays.
- **Deleting a context** puts all its recordings in the Trash at once. The confirmation names how many.
- **Resume** stays exact, with the new test for a list changed midway. Older journals and `recording.json` files read the same.
- **Privacy:**
  - documents are read locally, and neither they nor their text are kept;
  - `recording.json` and `contexts.json` hold the words taken from them (names) and the documents' file names;
  - the calendar is read only when a person turns it on.
- **The library changes shape:** contexts replace word lists in the sidebar. `CLAUDE.md`'s word-list notes and the mockups (`docs/design/mockups.html`) are updated with it.
- **The web app** needs its own reading of documents (pdf.js, a zip reader for .docx and .pptx) and has no model. Finding the words by rules is shared.
- **UI copy** (Dutch first, both catalogs, no technical words):
  - "Algemeen", "Context", "Woorden…", "Woorden en stukken", "Woorden van deze opname", "Woordenlijst van {context}", "Deze opname";
  - "Taal", "Nederlands", "Engels";
  - "Context verwijderen…", "„{context}” verwijderen? De {n} opnames in deze context gaan naar de prullenmand. De woordenlijst van {context} wordt verwijderd.", "{n} opnames verwijderen", "Verwijderen", "Annuleren";
  - "Opnemen in {context}", "Vergadering opnemen in {context}", "Opname voorbereiden…", "Vergadering voorbereiden…", "Import voorbereiden…", "Nieuwe context";
  - "{n} woorden van deze opname · {m} van {context}", "{n} woorden uit {bestand} worden vanaf nu gebruikt. Wat al gezegd is, wordt na afloop nagekeken.", "Nieuwe woorden worden in het verslag gezocht. Wat gevonden wordt, zie je bij de suggesties.", "Alles overnemen uit woordenlijsten";
  - "Zoeken in alle opnames", "{k} van {n} opnames doorzocht";
  - "Stukken toevoegen…", "{n} woorden gevonden", "Kon {bestand} niet lezen";
  - "Staat in {bestand}", "Staat in de woordenlijst van {context}";
  - "„{woord}” komt voor in {n} opnames van {context}. Toevoegen aan de woordenlijst van {context}?", "Toevoegen", "Negeren";
  - "Instellingen", "Agenda gebruiken".
  - Whether "context" is the right Dutch word for people who aren't technical is to be tried ("map", "project" and "onderwerp" are the alternatives).
