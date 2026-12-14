# ADR 0007: Suggestions after a recording: a language model proposes, the core and the audio decide

Status: accepted (December 2026)

## Context
M6 adds the "LLM pass" of the product plan. Mockup 4 ("Suggesties na afloop") shows the result:
- "3 suggesties" next to the transcript;
- cards such as "~~Kees~~ → **Cees** · zo gespeld in de rest van het verslag" and "~~de deadline van maar~~ → **de deadline van maart**";
- each card has Beluisteren, Negeren and Overnemen.

Apple's on-device model (Foundation Models, Apple Intelligence) runs on macOS and iOS 27, supports Dutch and has a 4,096-token context. A spike on 542 words of the FLEURS-nl transcript, with guided generation into `{fixes: [{old, new}]}`, found:
- real misrecognitions ("gebariseerde" → "gebaseerde", "Sunderbands" → "Sundarbans");
- wrong changes that read well but were not said ("vlugschriften" → "vluchtelingen");
- no-ops (old and new the same), and examples from the prompt echoed back as if they were in the text.

So the model's output cannot be shown as is. A language model knows what reads well, not what was said.

## Decision

### The core asks, validates and keeps the suggestions
- `suggestions.rs` holds a sans-IO `SuggestionSearch`, like M5's `Correction`.
  - The host runs the language model (`LlmJob` → `LlmAnswer`) and the scorer (`ScoreJob`). The core owns the prompt, the validation and the result.
- **Blocks.** The transcript is cut into blocks of whole sentences of about 350 words. A block the model reports as too long is asked again in two halves at a sentence boundary.
- **Prompt.** Dutch instructions with no examples, since the spike showed examples get echoed back:
  - find words speech recognition misheard;
  - change nothing that is right: no style, punctuation or case;
  - quote the words literally, one to four of them.
  
  The recording's word-list terms are listed as "words and names that occur in this recording". The answer's shape is fixed (`LLM_SCHEMA`); hosts build it with guided generation.
- **Validation.** A proposal is rejected, with the reason kept for evaluation, when:
  - it is empty, or changes more than 4 words into more than 6;
  - it changes no words (`corrections::changes_words`), or only their case;
  - it changes a number;
  - the changed words do not sound alike (`MIN_SOUND`, see Results);
  - its words are not in the block, compared without case and edge punctuation;
  - they are there more than twice, so it is too unclear which place is meant;
  - it crosses utterances, touches an edited word, or overlaps an earlier proposal;
  - it was dismissed before.
- **Name spelling** needs no language model:
  - Capitalized words of four letters or more that occur inside sentences are grouped by Dutch sound key. Because "c" before "e" or "i" may sound like "k" in a name, a second key reads every "c" as "k" ("Cees", "Kees").
  - A group with two spellings gets one spelling: the word list's, or the one a person wrote. Otherwise the one that occurs at least twice as often as any other, and at least twice. If there is no clear winner, nothing is suggested.
- **Acoustic check.** Every proposal that passes is scored against the recording's audio with M4's transducer rescoring (`ScoreJob`, `ParakeetScorer`): written words against new ones, over the same frames.
  - It is kept when its gain (log-probability of the new words minus the written ones) is above `MIN_GAIN` (−45).
  - A candidate the scorer skips as implausible (its first token is not among the model's likeliest at any frame) is not kept.
  - See Results for the threshold.
- **Stored in the transcript.** `Transcript.suggestions` holds what was kept, and `Transcript.dismissed` what a person ignored.
  - Both are left out of the JSON when empty, so older transcripts and the parity reference are unchanged.
  - A stored suggestion is found again by its start time and old text, so edits elsewhere don't move it. One whose words changed or were edited no longer applies and is dropped: a person's fix on its words (`edit_words`) resolves it at once, without counting as ignored.
- **Taking a suggestion over** (`accept_suggestion`) is a person's edit (`edit_words`), so its words are locked. **Ignoring one** (`dismiss_suggestion`) moves it to `dismissed`, and it is not made again.
- **Listening to one** (Beluisteren) plays its words with a second around them and stops (`PlayerModel.listen`). The transcript scrolls to them and highlights them while they play; the button then says Stoppen, and starting another one stops the first.

### Hosts
- SttKit has `protocol LanguageModel` with two implementations:
  - `FoundationLanguageModel`: greedy sampling, a `@Generable` mirror of the schema, and a context overflow reported as "too long";
  - `FakeLanguageModel`, for tests.
  
  `Suggestions.find` runs the language-model jobs, then the score jobs, on the recording's `audio-16k.f32`.
- The app looks for suggestions in the background after every import and recording, in the same queue as transcription, one recording at a time.
  - A transcript changed meanwhile (a fix) is looked at again.
  - "Suggesties zoeken" does it on demand for an older recording.
  - Without Apple Intelligence or Dutch support, only names are checked.
- The recording's toolbar shows "N suggesties" and opens the cards in an inspector:
  - clicking a card scrolls to its place, and suggested words have a dotted underline;
  - Overnemen and Negeren are each one undo step.
  
  iOS gets the cards later, as with M5's fixes.

### Not now
- An open-weights fallback model for Macs without Apple Intelligence would have to be downloaded. That needs the user's OK first, and is left for later.

## Results
FLEURS-nl as one 64.2-minute recording (8,307 words, 7.86% WER); see `eval/README.md`:
- **As the model answers,** 22% of its proposals that can be placed in the text are right and 18% wrong.
- **After validation and the audio check,** 48 suggestions are kept:
  - 28 right (58%);
  - 4 wrong (8%);
  - 16 that change one misrecognition into another.
  
  Taking over all of them brings the WER to 7.56%. The pass takes 1.9 minutes per hour of audio.

The audio check as first planned did not work. The speech model is sure of what it wrote, so right fixes score 10 to 42 nats below it, as wrong ones do. What separates them is sound: a misheard word sounds like what was said, and the model's rewrites don't. So the validation also requires the changed words to sound alike (`MIN_SOUND` 0.6, on the Dutch sound key) and leaves numbers alone. The audio check (`MIN_GAIN` −45) only rejects new words the audio clearly does not have. Both thresholds were tuned on this one recording.

## Consequences
- What the language model writes never reaches the transcript unchecked: it must be in the text, be a change of words, and the audio must not argue against it.
- A person decides about every suggestion; nothing is written on its own.
- Suggestions cost a language-model pass after each recording. It runs on the device, in the background.
