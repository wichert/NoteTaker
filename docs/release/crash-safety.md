# Crash-safety audit (M7)

Every file the app writes, and what is left when the app stops at any point:
- a crash or forced quit (SIGKILL);
- a power cut;
- a full disk;
- a second copy of the app;
- a file that can't be read.

The rule throughout: what was recorded or written by the user is never lost or overwritten, and every recording can be continued or finished.

## Files and how they are written

| File | Written | After a crash | After a power cut |
|---|---|---|---|
| `recording.json` | whole, atomically (temporary file, then rename) | the old or the new version | the same |
| `transcript.json` | atomically | the same | the same |
| `contexts.json` | atomically; the migration's saves (ADR 0010) also write `"migratedFrom": "word-lists.json"` | the same | the same |
| `word-lists.json` (before ADR 0010) | read once by the migration, then renamed `word-lists.migrated.json`, only after the migration's own save of `contexts.json` | still there, so the migration runs again: a `contexts.json` with the marker only finishes the rename; one without it (not from this migration) is merged with the lists first | the same |
| `contexts.damaged.json`, `word-lists.damaged.json` | a file that can't be read, moved aside (renamed) before anything is saved | moved or not yet: then it is moved at the next launch | the same |
| `audio.<ext>` (an import) | copied into a new folder, then `recording.json` | the folder without `recording.json` is removed at the next launch (**fixed**, see 4) | the same |
| `audio-16k.f32` | appended as it is recorded or decoded | everything appended, a half sample cut off on reopen | everything up to the last checkpoint (**fixed**, see 1) |
| `journal.jsonl` | a line per final segment, then a checkpoint. The word list (ADR 0010) is on the first checkpoint line after each change only; reading the journal carries it forward to the last checkpoint | all lines; a torn last line is cut off on open (**fixed**, see 2) | everything up to the last checkpoint (see 1) |
| `audio.m4a` | encoded to a temporary file, then moved into place | the old file or none: the recording is still "recording" and is finished again | the same |
| `Sync/state.json` (ADR 0012) | atomically, only after what came in with it is known to be saved | the old or the new version: with the old one, the same changes are fetched again | usually the same, but see "Left as is" |
| `Sync/Recordings/<id>.json` and `<id>/<digest>` (the version last synced, and its transcript) | the transcript first, in a file named after its content, then the `.json` that names it, atomically; then older transcripts go | the old or the new version, always whole. A transcript left over goes at the next save | the same, but see "Left as is" |
| `Sync/Deleted/…` (what a person deleted) | before the recording's folder goes, or the context leaves `contexts.json`; removed once iCloud has it, when an edit elsewhere brings the recording back, or when sync stops (another account, or iCloud's data deleted) | the deletion is sent at the next launch. If the app stopped before the folder went, the recording is still here: the other devices delete theirs, and this one keeps it, as private (a context still in `contexts.json` is sent again, and comes back). Never concluded from a folder that is missing | the same |
| `Sync/Temporary/` | files made here to be sent, and received ones just before they go into the library | emptied at the next start. What iCloud delivers is first copied to the system's temporary folder; after a crash such a copy stays there until the system clears it | the same |
| a recording from another device | its folder is made whole in `Sync/Temporary`, then moved into the library; its `audio.m4a` later, the same way | there or not, never half | usually the same, but see "Left as is" |
| `transcript.other.json` (then `transcript.other-2.json`, …) | atomically, before the recording is changed: of two versions that couldn't be merged, the one not taken, from this device or another | there or not; made again if not | the same |
| `device.json` (this device's id and name) | atomically | the old or the new version | the same |
| `library.lock` | held while the app runs | released by the system | the same |

## Findings and fixes

1. **Power cut during a recording.** The audio and the journal were never forced to disk, so the last part of both, possibly minutes, could be lost.
   - **Fix:** at every checkpoint, a few times a minute, `LiveRecording` `fsync`s the audio, then writes the checkpoint, then flushes with `F_FULLFSYNC`, which also empties the drive's own cache. In that order, a checkpoint never points past audio that is on disk.
   - A journal whose checkpoint is past the audio anyway (written by an older build) is now set aside, and the audio that is there is transcribed from the start, instead of resuming from a point that does not exist.
   - Tests: `aCheckpointPastTheAudioStartsOver`.
2. **A torn journal line lost the next segment too.** A crash in the middle of writing a line left it without a newline. After a resume, the next line was appended to the fragment, and both were unreadable. The transcript then missed that segment.
   - **Fix:** `LiveRecording.open` cuts a last line without a newline.
   - Test: `aTornJournalLineLosesNothingAfterIt`. It fails without the fix.
3. **Full disk.** Nothing checked free space. A write that failed partway left part of a chunk in `audio-16k.f32`, so every later sample was misaligned. **Fix:**
   - Recording asks first below 500 MB free (about two hours) and refuses below 100 MB.
   - During a recording, free space is checked every minute of audio. Below 100 MB the recording stops cleanly, is finished and kept, and the app says why.
   - An import is refused when the copy and its 16 kHz version don't fit.
   - A failed write is cut back to the last whole chunk.
   - A change that can't be saved (an edit, a word list) shows a message instead of being dropped silently.
   - Tests: `aFullDiskStopsTheRecordingAndKeepsIt`, `littleRoomAsksBeforeRecording`, `noRoomRefusesToRecord`, `aDiskFillingUpStopsTheRecordingAndKeepsIt`, `anImportThatDoesNotFitIsRefused`, `aChangeThatCannotBeSavedIsSaidSo`. On a real disk image, see "Runs" below.
4. **An interrupted import left an invisible folder.** A quit while a large file was being copied left a folder with a partial copy and no `recording.json`. The library never showed it, and it took up space for good.
   - **Fix:** at launch, a folder without `recording.json` that holds nothing but a partial copy is removed. One with more in it is shown as damaged.
   - Test: `anUnfinishedImportFolderIsRemoved`.
5. **A damaged word-list file was replaced by the next save.** It read as "no lists", so adding one list overwrote all the others for good. Since ADR 0010 the words are in the contexts.
   - **Fix:** a `contexts.json` that can't be read is moved aside to `contexts.damaged.json` first, and the library starts with "Algemeen". A `word-lists.json` that can't be read when it is migrated goes to `word-lists.damaged.json`.
   - A recording keeps a context id that is not a known context: it is shown in the first context, but its `recording.json` is not changed. Only moving it writes a new id. So putting `contexts.damaged.json` back as `contexts.json` brings every recording back to its context.
   - When the migration's `contexts.json` can't be saved, the migrated words are used in memory and nothing is renamed. No `contexts.json` is saved from a library whose contexts could not be read.
   - Tests: `damagedContextsAreKeptAside`, `damagedWordListsAreKeptAside`, `aDamagedWordListFileIsKeptAsideWhenMigrating`, `anUnknownContextIdIsLeftOnDisk`, `aMigrationInterruptedAfterSavingFinishesTheRename`, `wordListsAreNotLostWhenContextsCameFromElsewhere`, `migratedWordsAreKeptWhenContextsCannotBeSaved`, `aContextsFileThatCannotBeReadIsNeverSavedOver`.
6. **A damaged recording disappeared.** A `recording.json` that can't be read made the recording invisible, still on disk.
   - **Fix:** it shows as "Onleesbare opname" with an explanation, and can be deleted (to the Trash). Its stand-in is never saved over the file.
   - Test: `aDamagedRecordingStaysInTheLibrary`.
7. **A damaged transcript showed a spinner forever.**
   - **Fix:** "Het verslag kan niet worden gelezen", and the file is left as it is. This also covers a transcript from a newer version of the app, after going back to an older one.
   - Test: `anUnreadableTranscriptIsSaidSoAndLeftAlone`.
8. **Two copies of the app on one library.** A copy from the disk image next to the installed one, or a second build, would save recordings and word lists over each other.
   - **Fix:** a lock (`flock`) on `library.lock`. The second copy only says the library is open elsewhere.
   - Test: `aSecondCopyOfTheAppOnlyExplains`, `onlyOneAppUsesALibrary`.
9. **A kill during the encode at the end left a hidden file.** The temporary `.…m4a` file stayed in the recording's folder for good, about 14 MB per hour of audio. Seen in the kill runs below.
   - **Fix:** the encoder removes such a file before it starts. Finishing an interrupted recording therefore cleans it up.
   - Test: `anEncodeStoppedByACrashLeavesNothingBehind`.
10. **Free space read as 0 on some volumes.** On a disk image, macOS reports 0 bytes "for important usage" while 313 MB are free. Found in the full-disk runs: every recording stopped at once. A home folder on such a volume would have hit it too.
    - **Fix:** `DiskSpace` uses the larger of that figure and the plain free space.
11. **A resumed recording heard speech slightly differently.** Speech detection (Silero) has memory: an LSTM state carried from frame to frame. A resume started it afresh at the checkpoint, so the first speech onset after it could move by a few frames. In the kill runs, a segment started 0.26 s later than in the uninterrupted recording, and one word came out differently ("betreugenswaardige" for "betreurenswaardige"). Nothing was lost, but resume wasn't exact on the host side, as the core is.
    - **Fix:** the host keeps the detector's state per frame (320 numbers). Before each checkpoint line, it journals the state at the checkpoint's resume point (a `detector` line, which the core skips), and a resume restores it. About 1.7 KB per checkpoint. Imports keep no states.
    - Test: `aResumedRecordingHearsSpeechAsAnUninterruptedOneDoes`, with a fake detector that has memory. Without the fix, the segment starts differ.
12. **Quitting right after an edit.** Saves run in the background, and quitting didn't wait for them. Rare, since a save takes milliseconds, but it could lose the last edit.
   - **Fix:** the app waits for pending saves before it quits.
13. **A word-list change lost in a crash** (ADR 0010). Words added during a recording are used from the next utterance not yet transcribed, and the next checkpoint keeps the list (`Checkpoint.vocabulary`), so a resume uses the same words for the same segments as an uninterrupted recording. A change made after the last checkpoint is lost with the crash. The app then gives the recording's current words when it reopens it (`setVocabulary` after resume), so the change is made again from the first utterance not transcribed.
    - Tests: `resume_with_a_changed_word_list_matches_an_uninterrupted_run` (core), `aChangeLostInACrashIsMadeAgainOnOpen`, `theListIsInTheJournalOncePerChange`.
14. **A resume in the middle of speech changed the text after it.** Found in the iOS kill runs, but the same on the Mac. An utterance longer than 25 s is cut at its quietest point, inside a detector frame. A checkpoint there pointed at the cut itself, so a resume lost three things: the detector's state (kept at the ends of frames only, so no `detector` line was written), the frame grid (every later frame was shifted), and the open utterance (it began again at the next onset). Nothing was lost from the recording, but words and segment boundaries after that point differed from an uninterrupted run. The runs below missed it: FLEURS utterances are short, with a second of silence between them.
    - **Fix:** the checkpoint is at the first whole frame after the cut and says which utterance is open there (`continued` in the checkpoint line: where it starts, and until where it counts as speech). A journal from an older version, without it, still opens and finishes as it did.
    - Tests: `resume_in_the_middle_of_speech_matches_an_uninterrupted_run` and `an_older_checkpoint_in_the_middle_of_speech_still_resumes` (core), `aRecordingInterruptedInTheMiddleOfSpeechIsFinishedTheSame`. They resume from every checkpoint.
15. **Sync never heard that there was room again** (ADR 0012). Sounds aren't fetched with less than 500 MB free. A `URL` remembers its first answer about free space, and only a run loop makes it forget. Sync, which asks with the same `URL` each time and has no run loop, went by the first answer until the app was started again. So the sounds didn't come after a full disk had room again; the other way round, a disk that filled up wouldn't have stopped them. Found in the full-disk run of sync below. The checks around a recording don't have this.
    - **Fix:** `DiskSpace` clears what the `URL` remembers before it asks.
    - Test: `freeSpaceIsAskedAnew`, on a disk image. It fails without the fix.

## Left as is

- **A power cut while sync takes something in.** The order of the writes is as in the table, but sync doesn't force them to disk as a recording does. If the version last synced got to the disk and the recording's own files didn't, the older version (text, title, names) counts as an edit made here. It is then sent over the newer one, so the other device's edit is lost on all devices, without a copy beside it. If the cursor or the version last synced got to the disk and a received recording's folder didn't, that recording doesn't come again on this device until it is changed on another one (it is still in iCloud and on the others). A sound that is there but incomplete isn't fetched again. Not simulated.
- **A journal left next to a finished recording.** The app is killed after the recording is marked ready, but before the journal is removed. The journal is never read again; it takes a few hundred KB.
- **Suggestions interrupted by a quit** are not looked for again by themselves. "Suggesties zoeken" in the toolbar starts them.
- **The word-list search after a quit.** Words added during a recording are looked for in what came before once it is finished. If the app quits before that search, the recording keeps each such word's first segment (`midway` in `recording.json`, ADR 0010), so the search runs when the recording is next opened.
- **An import interrupted by a quit** starts over from the copied file at the next launch, already in `AppModel`. Its decoding and transcription are not resumed halfway, as a recording is: an import takes about a minute per hour of audio.

## Runs

All runs are on this Mac (M1 Max) with the app's real engines (`apple-eval`, `eval/README.md`), in December 2026. The scripts are in `eval/crash/` (`kill-runs.sh`, then `phase-kills.sh`; `full-runs.sh`); they write to `build/crash-runs/` or `$OUT`.

**Kills during finishing.** The first 100 FLEURS utterances (10 minutes) were recorded at 200× speed, so transcription fell 8 minutes behind, and killed at 10:00. A copy of that state was finished without further kills, as the reference: 1,261 words, 60 segments.

| Killed (SIGKILL) | State left | Finished afterwards |
|---|---|---|
| 1.5 s, 3 s and 5 s into finishing, one after another (transcribing the backlog) | "recording"; the journal grew with each run | **identical text** to the reference |
| during the speaker pass | "recording" | identical text |
| right after `transcript.json` was saved | "recording", plus the encoder's temporary file | identical text, and the temporary file is removed (before the fix for 9, it stayed) |
| during the `.m4a` encode | the same | the same |
| as `audio.m4a` appeared | already "ready" | nothing to do |

Against the same audio recorded without a kill, every segment before the kill is identical in start and words. Before the fix for 11, one segment started 0.26 s later.

**Full disk.** The whole FLEURS hour, recorded at 100× speed into a library on a 200 MB disk image, with 40 MB taken up.

| | With the free-space check (the app) | Without it (`--no-space-check`) |
|---|---|---|
| Free at the start | 159 MB | 159 MB |
| Recording stopped at | 17:00, as free space dropped below 100 MB | 39:21, when a write failed (ENOSPC) |
| Then | finished at once: ready, with 92 MB left | finishing failed: no room to put `audio.m4a` in place. The recording stayed "recording" |
| `audio-16k.f32` | whole samples | whole samples (the failed write was cut off) |
| After freeing 40 MB | | finished: ready, all 39:21 |

**Sync** (ADR 0012), on 29 December 2026: two copies of the app on this Mac, each with its own library, on real iCloud in test zones, with a fetch every 5 seconds (`eval/cloud/devices.py --two-macs`, scenarios `kills` and `full`).
- **40 kills** (SIGKILL), in turn on each copy, at a random moment up to 1.5 s after a round had begun; 36 were during a round. Between them words were fixed on both copies, in three recordings. In the end both had the same text, with **all 54 fixes**, and no error. Only fixes were under way, made just before 27 of the 40 kills. The recordings and their sounds were on both copies already, and nothing was deleted, so no kill hit a new recording or a sound coming in, or a deletion.
- **Little room:** with about 300 MB free, a recording's text arrives and its sound doesn't.
- **A full disk:** the library's disk image was filled until a write failed. macOS still said 18 MB were free, and small files could still be written, so the fix and a new recording's text, which arrived then, were saved. After making room, both sounds arrived within 3 to 6 s. A save by sync that fails was therefore not seen here; the tests cover it (`whatCouldNotBeSavedIsFetchedAgain`, `aChangeThatCouldNotBeSavedIsSavedTheNextTime`).
- **On an iPhone** (17 Pro, scenario `killed`): the app there and the one on the Mac killed in turn, 8 times, while they sent and took in changes. The same on both, every fix there. The 40 kills and the full disk weren't run on it.

**Power cut.** Not simulated: forcing one needs hardware. What the order of writes guarantees is in finding 1, and `aCheckpointPastTheAudioStartsOver` covers a journal ahead of its audio.

## Runs on iOS

The iPhone app writes the same files with the same code, so the findings above hold there too. What differs is who ends the app: the system, when it needs the memory, while the phone is locked. Going to the background and a memory warning therefore sync the audio and the journal at once (ADR 0011).

Run on an iPhone 17 Pro and on the iPhone 18 Pro simulator on this Mac, both with iOS 27.3, on 18 December 2026. The app itself runs, not `apple-eval`: `eval/crash/ios-kill-runs.sh` (`--simulator`) launches a Debug build, kills it, and relaunches it with `-FinishInterrupted YES`, which does what "Afronden" does. Output goes to a folder per run in `build/crash-runs-ios/` or `$OUT`.

**Kills (iPhone 17 Pro).** The 60-minute conversation (`conversation-60m`), recorded at 20× speed and killed with 3,012 s of audio on disk. A copy of that state was finished without further kills, as the reference: 8,361 words, 187 segments.

| Killed (SIGKILL) | State left | Last checkpoint |
|---|---|---|
| while recording | "recording" | 2,979.33 s |
| 1.5 s, 3 s and 5 s into finishing | "recording" | 3,006.46 s |
| during the speaker pass | "recording" | 3,006.46 s |

The kills came one after another on the same recording. Then it was finished:
- **identical text** to the reference, in the same 187 segments;
- the 184 segments before 3,002 s are identical to those of the same audio recorded without a kill;
- the journal is gone, and no temporary files are listed (hidden ones can't be seen from the Mac).

An earlier run with 10 minutes of audio had the same result for the two kills that landed. The phone had finished before the other three.

**Kills (simulator).** The 10-minute conversation (`conversation-10m`), recorded at 100× speed and killed with 481.6 s of audio on disk. A copy of that state was finished without further kills, as the reference: 1,343 words, 29 segments.

| Killed (SIGKILL) | State left | Last checkpoint |
|---|---|---|
| while recording | "recording" | 13.82 s |
| 1.5 s and 3 s into finishing | "recording" | 13.82 s |
| 5 s into finishing | "recording" | 36.61 s, in the middle of speech |
| during the speaker pass | "recording" | 475.14 s |
| right after `transcript.json` was saved | "recording", with the transcript | 481.60 s |

The kills came one after another on the same recording. Then it was finished:
- **identical text** to the reference, in the same 29 segments;
- the 27 segments before 472 s are identical to those of the same audio recorded without a kill;
- the journal is gone, and no temporary files are left.

Before the fix for 14, the text differed: 1,355 words against 1,353, in 29 segments against 27.

**Full disk (simulator).** The FLEURS hour, recorded at 100× speed into a library on a 200 MB disk image, with 40 MB taken up.

| | With the free-space check (the app) |
|---|---|
| Free at the start | 159 MB |
| Recording stopped at | 18:00, by the app, which says the iPhone is almost full and the recording was kept |
| Then | finished: ready, 2,245 words, with 74 MB left |
| `audio-16k.f32` | whole samples |

The app has no `--no-space-check`, so a write that fails was only tested on the Mac.

**On an iPhone,** the script does the same kills as on the simulator, without the one after `transcript.json` and the full disk; those were not run on a phone. It records the 60-minute conversation instead of the first 10 minutes, because a phone finishes those before the later kills can land. It records at 20× instead of 100×, because every look at the phone takes a while, and kills once 50 minutes of audio are on the phone. Wherever it runs, it fails when a kill didn't land where it was meant to (the recording was over already, for one), so it can't pass without having tested a crash. A call during a recording, and the system ending the app, are in the checklist of `docs/release/base-iphone.md`.
