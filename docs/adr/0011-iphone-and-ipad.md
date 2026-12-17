# ADR 0011: Notulist on iPhone and iPad: record and read, one universal app

Status: proposed (December 2026)

## Context
The macOS app ships. iOS was planned from the start (ADR 0001, `docs/research-and-design.md`: iOS 27 and later), and the groundwork is there:
- SttKit and NoteTakerUI declare `.iOS("27.0")`;
- `build-apple-core.sh` adds iOS slices to `SttCoreFFI.xcframework` when the Rust targets are installed;
- `DocumentText` and `RecordingStore.delete` already have `#if os(macOS)` branches;
- ADRs 0006, 0007 and 0008 already say what iOS gets later: fixes, suggestion cards, and no Sparkle.

A phone differs from a Mac in what matters for a recorder:
- **It is locked and put away** during a meeting. The app goes to the background, and the system may end it.
- **Calls, Siri and alarms** take the microphone.
- **No other app's sound** can be recorded.
- **Heat, battery and memory** are tight. An hour's recording is a long time for a phone in a pocket.
- **Long work in the background** is only allowed through specific APIs.

The core is sans-IO (ADR 0001), so none of this reaches it: it is all host work in SttKit and NoteTakerUI.

## Decision

### Scope of v1: record and read
- **In v1:**
  - recording with the microphone, and importing files (including sound files opened "in Notulist" from Files or Voice Memos);
  - transcription, live and final, with word lists;
  - speakers: live labels, the final diarization (ADR 0005), and naming and correcting speakers per paragraph (`set_speaker`);
  - playback, tapping a sentence to play it;
  - export and sharing;
  - contexts and word lists (ADR 0010), including words from documents, and the calendar (below);
  - the running recording on the Lock Screen and in the Dynamic Island, with Pause and Stop (a Live Activity, below).
- **Later,** as ADR 0006 and 0007 already say:
  - the fix flow: selecting words, `FixView`, and "Spreker kiezen" for selected words (`give_words`). The text is read-only in v1;
  - suggestion cards (`SuggestionsView`). `AppModel.findSuggestions` doesn't run on iOS in v1, so no battery goes to cards nobody sees. Word lists still work in the final pass.
- **No meeting recording.** iOS doesn't let an app capture other apps' sound, so there is no counterpart of the Core Audio tap (ADR 0009). `SystemAudioCapture` and `MeetingCapture` are macOS-only (`#if os(macOS)`), and "Vergadering opnemen" is hidden on iOS, not disabled. A meeting on the same phone, or through its speaker, is recorded with the microphone like any other.
- **No sync in v1.** Each device has its own library. Export and the share sheet move files between devices. Sync is a decision of its own (which service, conflicts, a recording that is open on two devices, the 230 MB an hour of `audio-16k.f32`) and gets its own ADR.

### Word lists during and after a recording, and the calendar
- **No "Woorden…" or "Stukken toevoegen…" during or after a recording on iOS** (Mac mockups 8 and 11). What they find in text already spoken comes back as suggestions, and suggestions aren't in v1. Words come from the context's list and from the sheet "Opname voorbereiden", before the recording starts.
- **A word from a document** has "Woorden uit <file> verwijderen" on its edit screen: the Mac's context menu on the table, which a list on a phone doesn't have.
- **The calendar applies to every recording, on every device, the Mac included** (it changes ADR 0010 section 6, where it was for "Vergadering opnemen" only). An iPhone has no meeting recording, but lies on the table at a meeting. The setting is called "Agenda gebruiken"; when it's on, a recording (and "Opname voorbereiden") reads the event happening now or starting within 10 minutes, as before. It stays off by default, and the permission text in `InfoPlist.xcstrings` already fits.

### One universal app
- **One app target, `NoteTaker-iOS`,** for iPhone and iPad, iOS 27, in `apps/apple/NoteTaker.xcodeproj`. Its only companion is the Live Activity's widget extension (below).
- **Its sources in `apps/apple/iOS/` are a thin `@main`:** the `WindowGroup`, opening files, scene phases, and the Info.plist, entitlements, privacy manifest and icon. All logic stays in SttKit and NoteTakerUI (CLAUDE.md), so the Mac and iOS apps share their models, and the project file stays small.
- **The iPad** gets the Mac's layout (`NavigationSplitView`); on the iPhone it collapses to a stack. The UI per device follows the iOS mockups (`docs/design/mockups-ios.html`).
- **Trade-off:** one target means the iPad can't get features the iPhone lacks without a check per device. Both run the same pipeline, so that hasn't been needed.

### Distribution: TestFlight first, the App Store later
- **TestFlight** for v1: an internal group first, signed for team RW4C3Y8FJF and uploaded with an App Store Connect API key in the release Mac's keychain, named by the scripts only, as for the Mac (ADR 0008).
- **The App Store** once the on-device numbers and the crash tests below hold.
- **No Sparkle:** iOS updates through TestFlight or the App Store (ADR 0008). Sparkle stays in the Mac app target only.
- Version numbers follow the Mac's: the same `MARKETING_VERSION`, and the commit count as `CFBundleVersion`.

### Audio session
- **Category `.playAndRecord`**, with:
  - `.allowBluetoothHFP`, so AirPods and other headsets can be the microphone;
  - `.defaultToSpeaker`, so playback comes from the loudspeaker, not the earpiece.
- It is made active when a recording starts and before playback (`PlayerModel`), and inactive when both have stopped.
- **The mode** is `.default` or `.measurement`: with or without the system's voice processing (echo cancellation, noise reduction, automatic gain). Voice processing helps a phone call, but may hurt speech recognition. It is **chosen by WER on recordings made on an iPhone**, not by guess.
- `MicrophoneCapture` stays the one capture type. A new input (AirPods connect) is followed as on the Mac, through `AVAudioEngineConfigurationChange`, which needs checking on iOS.

### Interruptions
- **A call, Siri or an alarm** interrupts the audio session. On the interruption's start, the capture pauses, as "Pauze" does (`AppModel.pauseRecording`). Nothing is lost: the paused time is simply not in the recording.
- **When it ends with `.shouldResume`,** the capture goes on by itself.
- **Otherwise** the recording stays paused, and the record screen says so, with "Verder opnemen".

### Recording with the screen locked
- **`UIBackgroundModes: audio`** keeps capture, the live pass and the journal running while the screen is locked or another app is in front.
- **Compute units: the Neural Engine, not the GPU.**
  - The models are made for the Neural Engine, which uses far less power than the GPU.
  - An app in the background may use the Neural Engine, but not the GPU.
  - FluidAudio's Parakeet encoder and Silero VAD already default to `.cpuAndNeuralEngine`. `ParakeetScorer` is `.cpuOnly`.
  - **The gap:** FluidAudio's diarizer models default to `.all`, which may pick the GPU, so the final `RunDiarization` could fail or slow down in the background. `FluidSpeakerEngine` pins them to `.cpuAndNeuralEngine` on iOS.
- **The GPU never runs during a recording.** Whether it is worth using for an import in the foreground (faster, for more battery) is decided by measurements only, and an import falls back to the Neural Engine when the app goes to the background.

### The recording on the Lock Screen and in the Dynamic Island
- **A Live Activity** shows a running recording while the phone is locked or another app is in front (mockups 2e–2h in `docs/design/mockups-ios.html`). A recorder that is put away needs a way to see that it still runs, and to pause or stop it without unlocking.
- **What it shows:** that it is recording or paused, and the elapsed time. Nothing else: no transcript text, no title, no context name. The Lock Screen is visible to anyone at the table.
  - The time is a system timer (`Text(timerInterval:)`) from the start, minus the paused time, so the activity is updated only when the state changes (recording, paused, finishing, done), not every second.
- **Pause and Stop** (and "Verder opnemen" when paused) are buttons, made with `LiveActivityIntent`s. They run in the app's own process and call `AppModel.pauseRecording`, `resumeRecording` and `stopRecording`, like the record screen. They work without unlocking: Stop only ends the recording, it never removes anything.
  - **Open question:** after an interruption that ends without `.shouldResume`, iOS may refuse to start the microphone again while the app is in the background. Then "Verder opnemen" opens the app (after unlocking) and resumes there. Checked on an iPhone before TestFlight.
- **After Stop** the activity shows the final pass ("Opname afronden", with what it is doing and how far along), then "De opname is klaar" without the title, and is dismissed after an hour. Tapping it opens the recording.
  - If the system's own progress for the `BGContinuedProcessingTask` (below) is shown on the Lock Screen too, the activity ends at Stop instead, so there is one progress, not two.
- **A widget extension, `NoteTaker-iOSActivity`,** draws the activity: a second target, for the Lock Screen and the Dynamic Island only. The activity's attributes and its intents are in a small library in the NoteTakerUI package that both targets use; the extension doesn't link SttKit or the core. `NSSupportsLiveActivities` is in the app's Info.plist.
- **Trade-off:** the extension is a second target to sign, build and upload, against "one app target" above. Lock Screen controls are what a recorder in a pocket needs most, so v1 has them.

### Being killed, and finishing in the background
- **Being killed** is handled by ADR 0004. The journal and `Core::resume` bring the recording back as interrupted on the next launch, with "Doorgaan met opnemen" and "Afronden". Nothing changes in `Core::checkpoint` or the journal format.
- **Going to the background and a memory warning** sync the audio, then the journal, right away, not at the next checkpoint. This is the order of `LiveRecording`'s checkpoints (`docs/release/crash-safety.md`), so a journal never points past the audio on disk.
- **The final pass and imports** (transcription and `RunDiarization`) can take minutes. They run in a **`BGContinuedProcessingTask`**: the system shows their progress and lets them go on when the person leaves the app.
  - If the system ends the task, the recording stays `importing` and resumes on the next launch, as `AppModel` already does for an import interrupted on the Mac.
  - **Trade-off:** a task ended halfway may do part of its work again on the next launch. That costs time, never text, and it is rare enough to leave the core as it is.

### Heat, battery and memory
- **Heat:** the host watches `ProcessInfo.thermalState`. Measure first. If the live pass costs too much at `.serious`, the live pass slows down: the open utterance is transcribed again less often.
  - `CoreConfig::live_interval_ms` (2 s) sets that now, for a whole recording. Changing it during a recording needs a core setter, like `set_vocabulary`, and the resume tests must cover it.
  - Capture, final passes and the journal never slow down or stop. Live text only lags (ADR 0004).
- **Memory:** measure the peak of a one-hour recording (live, then final pass) and of a one-hour import on a device; on the Mac the spike peaked at about 655 MB. The increased-memory-limit entitlement (`com.apple.developer.kernel.increased-memory-limit`) is added only if the numbers need it.
- **Battery:** measured with the same one-hour recording, screen locked: percent used and thermal state over time.

## Evidence
None yet: the spike ran on a Mac only. Before TestFlight, on an A17 Pro or A18 iPhone, with the results in `docs/release/base-iphone.md` (like `base-m1.md`):
- speed (× real time) and peak memory of importing the FLEURS-nl hour, on the Neural Engine and on the GPU;
- a one-hour live recording with the screen locked: battery, thermal state, peak memory, and WER against the Mac on the same audio, in both audio session modes;
- the crash tests of `docs/release/crash-safety.md`: killed during a recording, a call during a recording, a full disk;
- the Live Activity: Pause, Stop and "Verder opnemen" from the Lock Screen after a call, with the app in the background; and whether the system shows the `BGContinuedProcessingTask`'s progress next to it.

`apple-eval` is a Mac command-line tool, so these run from `SelfTest` with a measuring mode (Debug builds only) that writes a JSON report. The parity reference (88 segments, 907 words) also runs on the iOS simulator, as SttKit's `roundTripMatchesRustHost`: a third host.

## Consequences
- **Nothing on the Mac changes.** The macOS-only code is gated, not changed. The Mac app, its tests and `release.sh --unsigned` stay as they are.
- **CI builds and tests for iOS too:** the iOS Rust targets, SttKit and NoteTakerUI on the iOS simulator, and the iOS app unsigned, with its Live Activity extension. An xcframework without iOS slices fails the build instead of being skipped.
- **Copy that says "Mac"** gets a wording for any device ("op dit apparaat"), or a version per platform where the Mac's text should stay. `scripts/check-strings.py` covers the iOS catalogs.
- **Two libraries for people with a Mac and an iPhone,** until sync. Export moves a recording's text; moving a whole recording between devices waits for sync.
- **The transcript text** needs a `UITextView` next to the Mac's `NSTextView` (`ParagraphText`). What isn't AppKit (the attributed string, word places, `TextHighlight`) moves to shared code, so both views and `HighlightTests` use it, and the fix flow later adds selection to the same view.

## Next steps (not in v1)
- The fix flow on iOS: selection in the text, `FixView` in a sheet or popover, `give_words`.
- Suggestion cards, and `findSuggestions` after every recording.
- Sync between devices (its own ADR).
- A Share extension, to import a sound file or add a document's words from another app.
- An Action button control (and a Control Center control) to start a recording.
- The App Store, after TestFlight.
