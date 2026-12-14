# Evaluation

| What | How |
|---|---|
| Word error rate | `python3 eval/wer.py results.jsonl [--field hyp\|hyp_direct]` (no dependencies; NFC, lowercase, no punctuation) |
| Dutch FLEURS test set | `eval/fetch-fleurs.sh` → `eval/data/fleurs-nl/` |
| Our recordings | `eval/recordings/` (see its README) |

Baselines from the spike (`docs/spike-report.md`), Parakeet v3, M1 Max:

| Engine | WER through the core | Speed |
|---|---|---|
| Core ML (FluidAudio) | 7.56% | 66× real time |
| Browser, WebGPU fp16 | 7.51% | 39× real time |
| One-hour stream, Core ML, final pass | 8.0% | 59× real time |

## The app's own pipeline (M1)

`apps/apple/Tools/apple-eval` runs SttKit exactly as the app imports a file: decode to 16 kHz → Silero VAD → final pass. It reads the models from the app's folder, so open the app once first (or pass `--models DIR`).

```bash
cd apps/apple/Tools/apple-eval
swift run -c release apple-eval concat --tsv ../../../../eval/data/fleurs-nl/test.tsv \
  --audio-dir ../../../../eval/data/fleurs-nl/test --out ../../../../eval/results/concat-m1.json
```

M1 result, M1 Max, December 2026. All 364 FLEURS-nl test utterances joined into one 64.2-minute file:

| | |
|---|---|
| WER | **7.86%** (target ≤ 8.0%): 497 substitutions, 90 deletions, 72 insertions on 8,384 words |
| Speed | **59.6× real time** (target ≥ 40×): 64.6 s for 64.2 min, model loading excluded |
| Segments | 408 utterances from the VAD, longest 22.9 s |

The nightly run is still to come.

## Live recording (M2)

`apple-eval live` "records" the same joined FLEURS audio as if it came from a microphone, at `--speed` × real time. Audio goes in 100 ms chunks through `LiveRecording`: live text, then the final pass. Every `--report-every` seconds it logs the backlog (audio recorded but not yet transcribed) and the resident memory.

`--kill-after S` makes the process kill itself (SIGKILL) after S seconds of audio. `apple-eval resume --store DIR` then picks up the interrupted recording, as the app does after a relaunch. It records on, or only finishes with `--finish`.

```bash
cd apps/apple/Tools/apple-eval && swift build -c release && cd ../../../..
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
$E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --speed 1 --out eval/results/soak-m2.json
```

M2 results, M1 Max, December 2026.

**Soak test:** 64.2 minutes recorded at real time.

| | |
|---|---|
| Backlog | **flat**: 0.1 s at every minute mark, largest 1.2 s; first ten minutes 0.10 s on average, last ten 0.11 s |
| Live passes | 1,294, none skipped; capped at the last 6 s of an utterance, one at a time |
| Engine load | 214 s of ASR and VAD for 3,851 s of audio (5.6%) |
| Memory | 98–369 MB resident, no growth |
| Final text | **7.86% WER**, the same as importing the file |
| Done after Stop | 3.0 s, including writing the 64-minute `.m4a` |

**Kill test:** the first 100 utterances (19 minutes) at 10× speed, killed at 5:00 of audio, then resumed.

| | |
|---|---|
| Journal | resumed from 4:53.6 with 30 final segments: only the last 6.4 s were transcribed again |
| Recording on to the end | **7.54% WER**, identical to an uninterrupted run (same substitutions, deletions and insertions) |
| Finishing instead (`--finish`) | the 5 minutes were done 0.3 s after opening |

## Speakers (M3)

`apple-eval diarize` runs SttKit's speaker pipeline on audio files and writes RTTMs for `eval/der.py`. Per file, under `--out`:

- `turns/`: FluidAudio's offline speaker pass on the whole file, without transcription;
- `final/`: the speakers of the transcript's words after an import;
- with `--live`, `live/`: the labels shown while "recording" the file at `--speed` × real time;
- with `--live`, `live-final/`: the same recording after Stop.

`--speaker-threshold`, `--speaker-window` and `--speaker-min-new` override the live settings; `--live-only` skips `turns` and `final`.

The data comes from `eval/data/` (not in git):
- AMI SDM test meetings ES2004a, IS1009a, EN2002a and TS3003a (Array1-01), with references and UEMs from `pyannote/AMI-diarization-setup` (`only_words`);
- `conversation-60m.wav` (and its first 10 minutes, `conversation-10m.wav`): 4 Dutch speakers from the Multilingual LibriSpeech test split, joined into turns by `eval/make_conversation.py`.

```bash
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
$E diarize --audio "$(ls eval/data/ami/audio/*.wav | paste -sd, -)" --out eval/results/m3/ami --live --speed 30
python3 -I eval/der.py eval/data/ami/rttm eval/results/m3/ami/final --uem eval/data/ami/uem
python3 -I eval/der.py eval/data/mls-nl/conversation-60m.rttm eval/results/m3/dutch/live/conversation-60m.rttm --stability 600
```

M3 results, M1 Max, December 2026. DER with a ±0.25 s collar; "overlap skipped" leaves out stretches where two people speak at once.

**AMI, 4 meetings (92 minutes).** These numbers check the integration; they say little about Dutch.

| | DER, overlap skipped | DER, overlap scored |
|---|---|---|
| Speaker pass alone (`turns`) | **13.6%** | 19.8% |
| Transcript after import (`final`) | 21.0% | 31.9% |
| Live labels (`live`) | 21.7% | 32.4% |

- **The speaker pass alone is in line with FluidAudio's published 12.0%** on these meetings. It finds 4, 4, 3 and 2 of the 4 speakers: in IS1009a and TS3003a it merges people.
- **The transcript scores worse mainly through missed speech, not through wrong speakers.** Its RTTM covers only the words, so pauses inside turns and speech without words count as missed. Confusion (speech given to the wrong person) is about the same as the speaker pass: 1.0–7.4% per meeting against 1.6–8.2%.
- **Live labels** come within one point of the final ones. They show 4–7 speakers where there are 4. The extra labels are short stretches, and they are gone after Stop. The speakers are then numbered 1, 2, 3… in the order they first speak (ES2004a: the live labels used 1–7, and the four final speakers read 1, 2, 3, 4 down the page).

**Dutch, 1 hour, 4 speakers.**

| | |
|---|---|
| DER after import | **2.7%** (missed 0.5, false alarm 1.5, confusion 0.8) |
| DER of the live labels | **3.0%** |
| DER after Stop | 2.7%. Numbered by first appearance, live Spreker 2 and 3 swap: one speaker's first turn was too short to start a live label |
| Stability, live | **≥ 95.1%** of each speaker's speech on their main label in every 10-minute block (target ≥ 95%) |
| Stability after Stop | ≥ 95.7% |
| Speaker pass | 18.9 s for 60 minutes (191× real time) |
| Import with speakers | 51.3 s (70× real time); the speaker pass runs alongside transcription |
| Done after Stop | 22.2 s, at 30× speed (mostly the speaker pass, 19 s) |

**Live threshold.** Swept on the 10-minute Dutch conversation and ES2004a (live DER, overlap skipped):

| Threshold | Dutch | ES2004a | Speakers shown on ES2004a |
|---|---|---|---|
| 0.2 | 41.7% (2 of 4 people) | 22.5% | 7 |
| **0.25** | **3.4%** | **21.9%** | 7 |
| 0.3 | 7.1% | 24.1% | 15 |
| 0.4 | 7.1% | 25.6% | 34 |
| 0.5 | 9.6% | 31.0% | 52 |

0.25 is the default. A minimum of 3 s instead of 1.5 s before a new speaker merged the Dutch speakers. On the full hour, 0.3 gave 10.4% against 3.0%.

**Your recordings** set the target for M3's DER. None are in `eval/recordings/` yet; see `recordings/README.md` for the speaker label format.

## Word lists (M4)

`--vocabulary FILE` gives `apple-eval concat`, `fleurs` and `live` a word list (format: `recordings/README.md`), and `--vocabulary-boost B` overrides how much worse a term may score and still be written (default 4). `eval/vocab.py` makes a list of the names in the references and counts how often each term is written right:

```bash
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
T=(--tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test)
python3 -I eval/vocab.py names --tsv eval/data/fleurs-nl/test.tsv > eval/results/m4/fleurs-names.txt
cat eval/results/m4/fleurs-names.txt eval/vocabulary/distractors-nl.txt > eval/results/m4/names-and-distractors.txt
$E concat $T --out eval/results/m4/concat-names.json --vocabulary eval/results/m4/fleurs-names.txt
python3 -I eval/wer.py eval/results/m4/concat-names.json
python3 -I eval/vocab.py hits --list eval/results/m4/fleurs-names.txt eval/results/m4/concat-{none,names}.json
```

- **Names:** 273 capitalized words from inside the FLEURS-nl test references (names, places, languages), said 484 times.
- **Distractors:** `vocabulary/distractors-nl.txt`, 207 Dutch surnames, places and companies that FLEURS does not contain. "Leiden" is in it on purpose: the verb "leiden" is.
- **"Written right"** counts a term at most as often as the reference has it, per recording, with case and hyphens exact. **"Extra"** counts what is written more often than said.

M4 results, M1 Max, December 2026, FLEURS-nl test joined into one 64.2-minute file:

| List | Boost | WER | Names written right | Extra | Speed |
|---|---|---|---|---|---|
| none | | 7.86% | 294 of 484 (60.7%) | 3 | 59× real time |
| names (273) | 2 | 7.38% | 341 (70.5%) | 4 | 40× |
| names (273) | **4** | **7.25%** | **355 (73.3%)** | 5 | 40× |
| names (273) | 6 | 7.23% | 364 (75.2%) | 11 | 40× |
| names + 207 distractors | 4 | 7.30% | 355 (73.3%) | 6, of which 3 distractors (Jansen, Groen, Leiden) | 36× |

- **No WER regression:** a list lowers the WER, also with 207 names that are never said.
- **Boost 4 is the default.** 6 writes 9 more names right, but twice as many where they were not said.
- **Speed:** scoring runs the Parakeet decoder and joint as matrix products (Accelerate), for each frame and prefix of each candidate (ADR 0003). With 273 names it adds 34 s per hour of audio, an import takes 1.5× as long. 20 s of that re-encodes the audio. With Core ML calls it was 105 s (23× real time with 273 names, 14× with 480). At 36× real time a live recording keeps up:

**Recording with a word list:** the first 137 utterances (25.2 min) recorded at real time with the 273 names, `apple-eval live --limit 137 --speed 1 --vocabulary eval/results/m4/fleurs-names.txt`.

| | |
|---|---|
| Backlog | **flat**: 0.1 s at most minute marks, 0.5 s twice; largest 1.6 s |
| Live passes | 517, none skipped |
| Engine load | 84.7 s for 1,513 s of audio (5.6%) |
| Memory | 293–394 MB resident, no growth |
| Final text | **6.94% WER**, 110 of 153 names written right (71.9%), 5 extra: the same as importing those 25 minutes |
| Done after Stop | 9.2 s |
- **Misses** are mostly names that are also words and differ only in case ("Minister-president", "Middeleeuwen", "Koude Oorlog"), and names the model hears very differently ("Brzezinksi", "Españolagrondvink"). The first need the audio to favor the name; the second need an alternative in the list.

**Your recordings** set the real target: a `words.txt` next to them, see `recordings/README.md`.

## Fixes (M5)

Does fixing a name once find its other wrong places? `apple-eval concat --keep DIR` keeps the transcript, the 16 kHz audio and each utterance's time span. `eval/correct.py tasks` then makes one fix per name that the references contain at least twice and the transcript gets wrong at least once: its first wrong place, as a person would select and fix it. `apple-eval correct` runs each fix's search the way the app does (ADR 0006), and `eval/correct.py score` counts:

```bash
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
K=/tmp/fleurs-kept   # 250 MB of audio: not in the repository
$E concat --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test \
  --out eval/results/m5/concat-kept.json --keep $K
python3 -I eval/correct.py tasks --dir $K > eval/results/m5/tasks.json
$E correct --dir $K --tasks eval/results/m5/tasks.json --out eval/results/m5/found.json
python3 -I eval/correct.py score --tasks eval/results/m5/tasks.json eval/results/m5/found.json
```

- **Places** of a name are found by aligning each utterance's reference with the words written in its time span. **Same words** are the fixed words again (case and punctuation aside); **misheard differently** is anything else. Places where the name was not written at all cannot be selected and are left out.
- **Proposed** places are listed in the popover; **checked** ones are fixed by "N plekken verbeteren" unless the person unchecks them. A proposal where the reference has no such name is **false**.
- `--vocabulary-boost B` overrides how far below what was written a fix may score and still be proposed (default 6).

M5 results, M1 Max, December 2026, FLEURS-nl test as one 64.2-minute recording (7.86% WER). 70 fixes, 47 of them of letters and 23 of case only:

| Fixes of letters (47) | Boost 4 | **Boost 6** | Boost 8 |
|---|---|---|---|
| Other wrong places, same words (11) | 11 proposed, 10 checked | 11, 10 | 11, 10 |
| Other wrong places, misheard differently (29) | 12 proposed, 6 checked | **14, 6** | 16, 6 |
| False proposals | 104 (4 checked) | 104 (4 checked) | 107 (4 checked) |
| Name right after the fix and its checked places | 80.8% | 80.8% | 80.8% |

- **Same words are always found.** The one left unchecked is "Dat" fixed to "Dit": with 99 other places it counts as a common word, and those 99 are the bulk of the false proposals, all unchecked.
- **The 4 checked false proposals** are "Davy" where the reference spells the same person "Davey" or "Daveys".
- **Misheard differently:** found are "Pitvitemeren", "Xian.", "wels" (Wales), "goma", "Besinski", "Sint Pietersplein". Missed are places heard very differently ("weldkaart" for Card, "operatiedragon"), and some alignment misses.
- **Fixes of case only** ("aarde" to "Aarde") find 2 of 18 other places and propose 3 that are wrong (one of them checked: "zo'n" to "Zon"): the audio rarely favors a capital, which is what keeps "Leiden" off the verb "leiden".
- **Time:** 0.55 s per fix on average, 4.6 s at most ("Mety" to "METI", whose sound key matches many short words).

## Suggestions (M6)

How many suggestions are right, and how many of the transcript's errors do they fix? `apple-eval suggest` runs the app's suggestion search (ADR 0007) on the transcript `concat --keep` left. That is Apple's on-device language model per block of about 350 words, the name check, and the audio check. `eval/suggest.py` labels every proposal it can place with the reference there (`eval/align.py`, shared with `correct.py`):
- **right:** the new words are what was said;
- **wrong:** the old words already were;
- **other:** neither, usually one misrecognition changed into another.

```bash
python3 -I eval/correct.py tasks --dir $K > /dev/null   # $K as in Fixes (M5)
$E suggest --dir $K --out eval/results/m6/found.json [--vocabulary FILE]
python3 -I eval/suggest.py $K eval/results/m6/found.json [--show] [--min-gain G]
```

The run needs Apple Intelligence with Dutch. The model answers greedily, so a rerun gives the same proposals. `--show` lists every proposal with its label, gain and verdict.

M6 results, M1 Max, December 2026, the same 64.2-minute FLEURS-nl recording (8,307 words, 659 word errors, 7.86% WER). The core's rules were tuned on this run, so these numbers are optimistic until other recordings are added:

| | Proposals | Right | Wrong | Other |
|---|---|---|---|---|
| Model, as it answers (first run, placed in the text) | 100 | 22 (22%) | 18 | 60 |
| Model, after the text rules, before the audio check (gain −2) | 86 | 22 (26%) | 12 | 52 |
| **Model, kept** (sounds alike ≥ 0.6, no numbers, gain > −45) | **46** | **26 (57%)** | **4** | **16** |
| Names spelled two ways, kept | 2 | 2 | 0 | 0 |

- **The audio score alone does not separate right from wrong.** Parakeet is sure of what it wrote, so right fixes score −10 to −42 against it ("aanduing" → "aanduiding" −19.6, "ongevel" → "ongeval" −41.7). The −2 the plan started with kept 1 suggestion, which was wrong ("Cuomo 53" → "54").
- **Sounding alike does separate them.** A misheard word sounds like what was said; the model's rewrites don't ("grote vissen" → "kleine vissen", "creditcard" → "cash", "VS" → "Verenigde Staten", "de ziekte" → "de pest"). The core compares the changed words by Dutch sound key and rejects proposals below 0.6 (41 here). The audio check (gain > −45) then only removes new words the audio clearly lacks, and numbers are never changed.
- **The 4 wrong kept ones:** "fotografen" → "fotograf" (twice), "Bengaalse" → "Bengale", "nadat ze" → "Nadat zij".
- **The 16 "other" kept ones** change a misrecognition into another, sometimes closer ("Pohukawa" → "Pohukawai" for pohutukawa) and sometimes not ("Mety" → "Media" for METI). They replace no right word, but cost the person a look.
- **Effect:** taking over all 48 kept suggestions leaves 634 word errors (7.56% WER, from 7.86%). The right ones fix 28 errors, 4.2% of all: the language model finds misspelled words and names, not the bulk of the errors.
- **Time:** 124 s for the hour (121 s language model, 2.8 s scoring), 1.9 minutes per hour of audio, in the background after a recording.

## Release checks (M7)

`apple-eval live` also reports, every `--report-every` seconds, the physical footprint (what Activity Monitor shows) and CPU time.
- After Stop, it reports the CPU and time the finishing took, and the peak footprint.
- `--suggest` runs the suggestion pass after Stop, as the app does, and samples the Mac's memory in use while the system language model runs.
- A full disk stops the recording and finishes it, as in the app. `--no-space-check` leaves out the free-space check, so recording goes on until a write fails.

```bash
$E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --speed 1 --suggest --out eval/results/m7/hour.json
taskpolicy -b $E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --limit 110 --speed 1 --out eval/results/m7/slow-cpu.json
eval/crash/kill-runs.sh && eval/crash/phase-kills.sh   # kills while finishing, compared with an uninterrupted finish
eval/crash/full-runs.sh                                # recordings on a small disk image until it is full
```

The results, and what they mean for a base M1 with 8 GB, are in `docs/release/base-m1.md` and `docs/release/crash-safety.md`.

## Meetings (ADR 0009)

`apple-eval live --echo MS,DB` "records" a meeting heard through the Mac's speakers: the audio as the Mac plays it, mixed through `AudioMixer` with the microphone hearing it again MS later and DB quieter (default 40 ms, −12 dB). Compare its WER with a plain run (headphones).

```bash
$E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --speed 10 --out eval/results/meeting/live-plain.json
$E live --tsv eval/data/fleurs-nl/test.tsv --audio-dir eval/data/fleurs-nl/test --speed 10 --echo 40,-12 --out eval/results/meeting/live-40_-12.json
```

`apple-eval macsound --seconds N [--out F.f32]` records N seconds of the Mac's sound through `SystemAudioCapture` and reports its loudness. macOS silently denies the permission to a bare command-line binary (it gets only silence), so run it as an app bundle:

```bash
mkdir -p /tmp/apple-eval.app/Contents/MacOS && cp $E /tmp/apple-eval.app/Contents/MacOS/
cp apps/apple/Tools/apple-eval/Info.plist /tmp/apple-eval.app/Contents/
/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string apple-eval" /tmp/apple-eval.app/Contents/Info.plist
codesign -s - -f /tmp/apple-eval.app
open -W --stderr /tmp/macsound.log /tmp/apple-eval.app --args macsound --seconds 10 && cat /tmp/macsound.log
```

Results are in ADR 0009.
