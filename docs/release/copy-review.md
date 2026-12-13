# Copy review (M7)

Every string in the app's three catalogs, in Dutch and English:
- `apps/apple/Packages/NoteTakerUI/Sources/NoteTakerUI/Resources/Localizable.xcstrings`, 152 strings;
- `apps/apple/macOS/Localizable.xcstrings`;
- `apps/apple/macOS/InfoPlist.xcstrings`: the app's name and the microphone prompt.

Sparkle's own windows (the update prompt and progress) come with Sparkle's Dutch and English translations.

## Rules checked

- **No technical terms** (`docs/design/mockups.html`). Format names stay in the export menu: "Ondertitels (SRT)", "Alle gegevens (JSON)" and "Tekst met tijden (Markdown)" name the kind of file you get.
- **The same word for the same thing:**

  | Dutch | English |
  |---|---|
  | opname | recording |
  | verslag | transcript |
  | uitschrijven | transcribe |
  | woordenlijst | word list |
  | spreker | speaker |
  | suggestie | suggestion |
  | verbeteren | fix |

  The app is "Notulist" in Dutch and "Note Taker" in English.
- **Dutch:** "je", not "u". Typographic quotes („…”) and ellipses (…).
- **English:**
  - Title Case for buttons, menu items and undo names; sentence case for headings, labels and messages.
  - Typographic apostrophes and quotes. No "please".
- **Catalogs:** every string used in code is in its catalog, with both languages and no stale entries. `scripts/check-strings.py` checks it, in CI too.

## Changes

| Where | Before | After | Why |
|---|---|---|---|
| Suggestion card button, en | Take | Accept | "Take" read oddly; Accept is the usual word for a suggestion |
| Undo name, en | Take Suggestion | Accept Suggestion | Same |
| Merge question, nl | Samengevoegd wordt alles wat ze zeggen aan één persoon gegeven. | Als je ze samenvoegt, komt alles wat ze zeggen bij één persoon. | A stiff passive |
| Merge question, en | Merging gives everything they say to one person. | If you merge them, everything they say goes to one person. | Follows the Dutch |
| Queued import, nl / en | Wacht op de beurt / Waiting for its turn | In de wachtrij / Waiting | "de beurt" reads as a slip |
| Finishing failed, nl / en | Afronden is niet gelukt… / Couldn't finish. Please… | Het afronden is niet gelukt… / Couldn't finish the recording. Try again later. | Like "Het downloaden is niet gelukt"; no "please" |
| Failed import, message | the system's error text (technical, sometimes English) | Notulist kan dit bestand niet uitschrijven. Misschien is het beschadigd, of zit er geen geluid in. | No technical terms; the error stays in `recording.json` |
| Failed import, title, en | Transcription did not succeed | Couldn't transcribe | Natural English |
| List status, en | Did not succeed | Failed | Same |
| Download failed, en | The download did not succeed. Please try again. | The download didn't finish. Try again. | Same |
| Word list help, en | Notulist writes… | Note Taker writes… | The English name |
| Buttons, en | Try again, Download speech recognition, New word list, Don't Remember (straight ') | Try Again, Download Speech Recognition, New Word List, Don't Remember (’) | Title Case; apostrophe |
| Fix dialog, en | For next recordings. | For future recordings. | Natural English |
| Self-test, en | Self-test, Run self-test, %lld segments… | Self-Test, Run Self-Test, %lld passages… | Title Case; "segments" is technical |

## New in M7

| Dutch | English |
|---|---|
| Zoeken naar updates… | Check for Updates… |
| Er is weinig ruimte op deze Mac | This Mac is low on space |
| Een opname van een uur heeft ongeveer 250 MB nodig. Maak ruimte vrij, of neem korter op. | An hour of recording takes about 250 MB. Free up some space, or record for less time. |
| Toch opnemen | Record Anyway |
| Er is niet genoeg ruimte op deze Mac om op te nemen. Maak eerst ruimte vrij. | There isn't enough space on this Mac to record. Free up some space first. |
| Deze Mac is bijna vol. De opname is gestopt en bewaard. | This Mac is almost full. The recording has stopped and was kept. |
| Er is niet genoeg ruimte op deze Mac om „%@” toe te voegen. | There isn't enough space on this Mac to add "%@". |
| „%@” kan niet worden toegevoegd. | "%@" can't be added. |
| Notulist is al geopend | Note Taker is already open |
| Er draait al een ander exemplaar van Notulist. Ga daar verder en stop dit exemplaar. | Another copy of Note Taker is already running. Continue there, and quit this one. |
| Onleesbare opname | Unreadable recording |
| Deze opname kan niet worden gelezen | This recording can't be read |
| Een bestand van deze opname is beschadigd. Als je de opname verwijdert, gaat die naar de prullenmand. | A file of this recording is damaged. If you delete the recording, it goes to the Trash. |
| Het verslag kan niet worden gelezen | The transcript can't be read |
| Het bestand is beschadigd of komt van een nieuwere versie van Notulist. De opname zelf is bewaard. | The file is damaged, or comes from a newer version of Note Taker. The recording itself has been kept. |

## For a native speaker to look at

- "Notulist klaarmaken" (setup title) and "Voorbereiden op deze Mac…": clear, but a little formal.
- "Bij „ook gezegd als” zet je hoe het verkeerd op papier kwam": figurative, since nothing is on paper. "…hoe het verkeerd werd geschreven" is plainer.
- The microphone prompt (InfoPlist) is unchanged. It reads well in both languages.
