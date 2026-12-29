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
  - suggestions (`SuggestionsView`, and the word-list suggestions of ADR 0010). One model flag, `AppModel.showsSuggestions`, is off in the iOS app: `findSuggestions` doesn't run after a recording or import, and no word-list search is queued (`bringUpToDate`, `searchAll`), so no battery goes to cards nobody sees. The views leave out what makes or shows them: the suggestions button and inspector, `FixView` and "Verbeteren…", "Spreker kiezen", the context page's word cards and "Zoeken in alle opnames". Word lists still work in the final pass.
- **No meeting recording.** iOS doesn't let an app capture other apps' sound, so there is no counterpart of the Core Audio tap (ADR 0009). `SystemAudioCapture` and `MeetingCapture` are macOS-only (`#if os(macOS)`), and "Vergadering opnemen" is hidden on iOS, not disabled. A meeting on the same phone, or through its speaker, is recorded with the microphone like any other.
- **No sync in v1.** Each device has its own library. Export and the share sheet move files between devices. Sync was a decision of its own (which service, conflicts, a recording that is open on two devices, the 230 MB an hour of `audio-16k.f32`), and has its own ADR since: 0012, through iCloud, off until a person turns it on. It gives the iPhone no other new features.

### Word lists during and after a recording, and the calendar
- **No "Woorden…" or "Stukken toevoegen…" during or after a recording on iOS** (Mac mockups 8 and 11). What they find in text already spoken comes back as suggestions, and suggestions aren't in v1. Words come from the context's list and from the sheet "Opname voorbereiden", before the recording starts.
- **A word from a document** has "Woorden uit <file> verwijderen" on its edit screen: the Mac's context menu on the table, which a list on a phone doesn't have. On iOS it asks first: it takes every word from that document off the list.
- **A document dropped on the record screen or a finished recording** is refused on iOS (an iPad can drag one there); a sound file dropped there is still imported. A context's page and "Opname voorbereiden" take documents.
- **The calendar applies to every recording, on every device, the Mac included** (it changes ADR 0010 section 6, where it was for "Vergadering opnemen" only). An iPhone has no meeting recording, but lies on the table at a meeting. The setting is called "Agenda gebruiken"; when it's on, a recording (and "Opname voorbereiden") reads the event happening now or starting within 10 minutes, as before. It stays off by default, and the permission text in `InfoPlist.xcstrings` already fits.

### One universal app
- **One app target, `NoteTaker-iOS`,** for iPhone and iPad, iOS 27, in `apps/apple/NoteTaker.xcodeproj`. Its only companion is the Live Activity's widget extension (below).
- **Its sources in `apps/apple/iOS/` are a thin `@main`:** the `WindowGroup`, opening files, scene phases, and the Info.plist, entitlements, privacy manifest and icon. All logic stays in SttKit and NoteTakerUI (CLAUDE.md), so the Mac and iOS apps share their models, and the project file stays small.
- **The iPad** gets the Mac's layout (`NavigationSplitView`); on the iPhone it is a stack. The UI per device follows the iOS mockups (`docs/design/mockups-ios.html`); see "The iPhone and iPad screens" below.
- **Trade-off:** one target means the iPad can't get features the iPhone lacks without a check per device. Both run the same pipeline, so that hasn't been needed.

### The iPhone and iPad screens
- **One test for the layout: the horizontal size class.** Compact (every iPhone, an iPad in a narrow Split View or Slide Over) gets the iPhone's stack: contexts, a context's page with its word list and recordings, a recording. Regular (an iPad full screen, upright or not) gets the Mac's split view. `LibraryLayout` (`\.libraryLayout`) is that test, in one place; the library, the record screen and the pages all go by it, so resizing an iPad's window moves between the two with the selection kept.
- **The stack's path follows `AppModel.selection`, both ways** (`LibraryRoute.path(for:from:in:)`, a pure function): what the person opens becomes the selection, and a recording selected elsewhere (a new one, the Live Activity's link, a file opened in the app) opens on its context's page.
- **One window on the iPad** in v1 (`UIApplicationSupportsMultipleScenes` is off, in `iOS/Info.plist`). The model holds what is presented (the file pickers, the prepare sheet, the questions, the recording alerts), the selection, and whether an import is selected (`selectsNewImports`, from the window's layout), all for one window. Several windows wait until they are asked for: they need that presentation state per window (each request tied to the window that made it), and a selection per window.
- **The record screen** lies over the library in a compact width (a full-screen cover that only Stop closes), and fills the detail in a regular width. Its buttons never move: a banner (an interruption, a document's words) takes height from the text. The alerts that can come during a recording are shown from it while it is up; one that comes as it closes is shown by the library once the cover has gone.
- **Stop while the recording is still starting** (the speech recognition being made ready, while the screen says "Spraakherkenning wordt voorbereid…" and Pause waits) cancels the start: the microphone is never started, a new recording goes as if it never was (on iOS its context shows, not its page), and a continued one stays interrupted. A start that fails after the Stop does the same, without an error. The final pass's background job begins at Stop, so the app keeps running until the start is done, and `stopRecording` returns only then, a second Stop too (Quit on the Mac waits for it). This is a model fix, so it holds on the Mac too, where Stop did nothing then.
- **No new recording while one is being finished:** the record button is disabled until the final pass is done, as on the Mac.
- **Imports on an iPhone don't navigate:** the list stays where it is and the row shows the progress ("Wordt uitgeschreven · 40%"). On an iPad in a regular width, as on the Mac, the first import is selected (`AppModel.selectsNewImports`).
- **Deleting is permanent on iOS:** there is no Trash to put a recording in (`RecordingStore.delete`), so the questions say so ("…worden verwijderd. Dit kan niet ongedaan worden gemaakt."), through device variations of the Mac's keys. A recording being made or finished can't be deleted.
- **"Nieuwe context" on an iPhone** asks for the name first; the sidebar adds one at once, as on the Mac.
- **An iPad's keyboard** has the Mac's keys: ⌘R records, ⌘I imports, ⌘. stops, space plays. They are shortcuts on the iOS controls; `LibraryCommands` stays the Mac's. "Opname voorbereiden…" and "Import voorbereiden…" are a long press on the record and import buttons.
- **Sharing** replaces exporting on iOS ("Delen"): the format first, then the share sheet, with the file written only when it is shared.
- **The settings** are a sheet from the gear: "Agenda gebruiken", a self-test (not during a recording) and "Over Notulist", with the measured size of the downloaded speech recognition.

### Distribution: TestFlight first, the App Store later
- **TestFlight** for v1: an internal group first, signed for team RW4C3Y8FJF and uploaded with an App Store Connect API key. The key is a file on the release Mac, outside the repository (`~/.appstoreconnect/private_keys`, where `altool` looks); the scripts only name it, as for the Mac (ADR 0008). `scripts/release-ios.sh` builds, checks and, after a question, uploads (`docs/release.md`).
- **The App Store** once the on-device numbers and the crash tests below hold.
- **No Sparkle:** iOS updates through TestFlight or the App Store (ADR 0008). Sparkle stays in the Mac app target only.
- Version numbers follow the Mac's: the same `MARKETING_VERSION`, and the commit count as `CFBundleVersion`.

### Audio session
- **Category `.playAndRecord`**, with:
  - `.allowBluetoothHFP`, so AirPods and other headsets can be the microphone;
  - `.defaultToSpeaker`, so playback comes from the loudspeaker, not the earpiece.
- It is made active when a recording starts and before playback (`PlayerModel`), and inactive when both have stopped (SttKit `AudioSession`, which counts the two uses; on the Mac it does nothing).
- **The mode** is `.default` or `.measurement`: with or without the system's voice processing (echo cancellation, noise reduction, automatic gain). Voice processing helps a phone call, but may hurt speech recognition. It is **chosen by WER on recordings made on an iPhone**, not by guess.
- `MicrophoneCapture` stays the one capture type. A new input (AirPods connect) is followed as on the Mac, through `AVAudioEngineConfigurationChange`, which needs checking on iOS. Its notifications come on the main queue, where pause, resume and stop are called, so one engine operation runs at a time. A restart the system refuses because a call has the hardware (its interruption not yet seen, or the microphone without a format meanwhile) is a pause, not the end of the recording: the app is told (`AudioSession.taken`), shows it paused, and the system's own interruption, if it follows, says why.

### Interruptions
- **A call, Siri or an alarm** interrupts the audio session. On the interruption's start, the capture pauses, as "Pauze" does (`AppModel.pauseRecording`). Nothing is lost: the paused time is simply not in the recording.
  - iOS 27 replaces the interruption notification with `AVAudioSession.didBecomeInactiveNotification` (an interruption when its `DeactivationContext.source` is `.system`) and `resumptionRecommendationNotification`. `AudioSession.interruptions()` turns them into `AudioInterruption.began(_:)` (`.call`, `.otherApp`, or `.unavailable` when no app took it: the deactivation has no `interruptionContext`, or its reason is the built-in microphone muted or its route gone) and `.ended(shouldResume:)`. Whether a call is going on comes from CallKit's `CXCallObserver`, read on the main queue; a call it learns of only after the microphone was taken sends `.began(.call)` again, and the pause then says "during a call".
  - The record screen says why it paused: "Gepauzeerd tijdens een gesprek", "Gepauzeerd: een andere app had de microfoon nodig", or "Gepauzeerd: de microfoon is even niet beschikbaar" (`ActiveRecording.pause`). After Stop it no longer does.
  - `AppModel` listens before the capture makes the session active, so an interruption at the very start is seen too. Pause and resume are taken only once the capture has started.
- **When it ends with `.shouldResume`,** the capture goes on by itself.
  - **In the background iOS refuses that to an app that wants the sound for itself** (`cannotInterruptOthers`), although it has just advised to resume. Seen on an iPhone on 2026-12-24: a call rejected after five seconds with the app in the background paused a recording for good, and 74 minutes of a meeting were lost. So `AudioSession.reactivate` then shares the sound (`.mixWithOthers`) and tries again. The price: until that recording ends, another app's sound no longer stops when it goes on, and may be recorded. A recording that starts, or goes on with the app in front, still has the sound for itself. Tried on the same phone that day: two recordings went on after a declined call.
  - If iOS still refuses, it is tried again after 1 and 3 seconds (`AppModel.resumeRetries`); iOS suspends the app about 5 seconds after the interruption.
- **Otherwise** the recording stays paused, and the record screen says so, with "Verder opnemen".
- **A recording that stays paused says so:** a notification with a sound (`PauseWarning`, `PauseNotification`), without the recording's title. It is planned 5 seconds ahead, so it comes when the app is suspended too, and is taken back when the recording goes on or stops. The first recording asks for permission. Not when an interruption has no end: iOS doesn't always tell.
- **Opening the app** lets a recording go on that the system paused, once the interruption is over (`AppModel.resumeAfterInterruption`), also without `.shouldResume`.
- **A pause of the person's own stays theirs:** an interruption during it neither changes it nor resumes it.

### Recording with the screen locked
- **`UIBackgroundModes: audio`** keeps capture, the live pass and the journal running while the screen is locked or another app is in front.
- **Compute units: the Neural Engine, not the GPU.**
  - The models are made for the Neural Engine, which uses far less power than the GPU.
  - An app in the background may use the Neural Engine, but not the GPU.
  - FluidAudio's Parakeet encoder and Silero VAD already default to `.cpuAndNeuralEngine` (its preprocessor runs on the CPU). `ParakeetScorer` runs the decoder and joint with Accelerate on the CPU, from the compiled models' weights, and otherwise uses the ASR models as loaded.
  - **The gap:** FluidAudio's diarizer models default to `.all`, which may pick the GPU, so the final `RunDiarization` could fail or slow down in the background. `FluidSpeakerEngine` pins them to `.cpuAndNeuralEngine` on iOS.
- **The GPU isn't used for an import either.** An import in the foreground might have been faster on it, for more battery, so that was measured: on an iPhone 17 Pro every import on the GPU failed (`docs/release/base-iphone.md`, "The GPU"), and the Neural Engine does an hour in 50 s.

### The recording on the Lock Screen and in the Dynamic Island
- **A Live Activity** shows a running recording while the phone is locked or another app is in front (mockups 2e–2h in `docs/design/mockups-ios.html`). A recorder that is put away needs a way to see that it still runs, and to pause or stop it without unlocking.
- **What it shows:** that it is recording or paused, and the elapsed time. Nothing else: no transcript text, no title, no context name. The Lock Screen is visible to anyone at the table.
  - The time is a system timer (`Text(timerInterval:)`) from the start, minus the paused time, so the activity is updated only when the state changes (recording, paused, finishing, done), not every second.
- **Pause and Stop** (and "Verder opnemen" when paused) are buttons, made with `LiveActivityIntent`s. They run in the app's own process and call `AppModel.pauseRecording`, `resumeRecording` and `stopRecording`, like the record screen. They work without unlocking: Stop only ends the recording, it never removes anything.
  - **Open question:** after an interruption that ends without `.shouldResume`, iOS may refuse to start the microphone again while the app is in the background. Then "Verder opnemen" opens the app (after unlocking) and resumes there. Checked on an iPhone before TestFlight.
- **After Stop** the record screen closes and the recording's transcript opens (mockup 2c), also for a Stop on the Lock Screen: a banner over the text so far says what is being done and how far ("Laatste woorden uitschrijven…", "Sprekers herkennen…"), with "Je kunt Notulist gerust verlaten; het afronden gaat door." once iOS has granted the time for that, and "Laat Notulist open tot de opname klaar is." if it refused. The activity shows the final pass ("Opname afronden", with what it is doing and how far along), then "De opname is klaar" without the title, and is dismissed after an hour. Tapping it opens the recording.
  - If the system's own progress for the `BGContinuedProcessingTask` (below) is shown on the Lock Screen too, the activity ends at Stop instead, so there is one progress, not two.
- **How it is built:** `AppModel.statusDisplay` (`RecordingStatusDisplay`; on iOS `RecordingActivityController`, set by `showRecordingsOutsideTheApp()`) is told of each change of state only. The buttons are `LiveActivityIntent`s pinned to the app (`allowedExecutionTargets = .main`) that call `RecordingControls.handler`, which is `AppModel.perform`. "Verder opnemen" is also an `AudioRecordingIntent`; if the microphone can't start from the background, it continues in the foreground and tries again there (`RecordingAction.resumeInApp`, which says so if it still can't). Resuming a recording that already goes on (a card that was behind) counts as done, so it doesn't open the app. Stop returns at once and the final pass goes on as background work. A tap opens `notetaker://recording/<id>` (`RecordingLink`, `CFBundleURLTypes`), which `AppModel.open` selects instead of importing.
  - A new recording's activity ends every other one, a "De opname is klaar" still shown included. Activities left by a crash are ended at the next launch. Nothing is shown for a recording after its end was sent.
  - An activity can't be started from the background: when the app comes to the front, the status is shown again (`AppModel.refreshRecordingStatus`), which starts one if there is none. Nothing is shown before the recording's first status, so the timer never counts from 0:00 for a continued recording.
  - The Lock Screen card stays under iOS's 160 pt (at most 142 pt, its text no larger than xLarge).
- **A widget extension, `NoteTaker-iOSActivity`,** draws the activity: a second target, for the Lock Screen and the Dynamic Island only. The activity's attributes and its intents are in a small library in the NoteTakerUI package that both targets use; the extension doesn't link SttKit or the core. `NSSupportsLiveActivities` is in the app's Info.plist.
- **Trade-off:** the extension is a second target to sign, build and upload, against "one app target" above. Lock Screen controls are what a recorder in a pocket needs most, so v1 has them.

### Being killed, and finishing in the background
- **Being killed** is handled by ADR 0004. The journal and `Core::resume` bring the recording back as interrupted on the next launch, with "Doorgaan met opnemen" and "Afronden". Nothing changes in `Core::checkpoint` or the journal format.
- **Going to the background and a memory warning** sync the audio, then the journal, right away, not at the next checkpoint. This is the order of `LiveRecording`'s checkpoints (`docs/release/crash-safety.md`), so a journal never points past the audio on disk.
- **The final pass and imports** (transcription and `RunDiarization`) can take minutes. They run in a **`BGContinuedProcessingTask`**: the system shows their progress and lets them go on when the person leaves the app.
  - `AppModel.backgroundWork` (NoteTakerUI `BackgroundWork`; the iOS app sets `ContinuedProcessing`) gives each job (a stopped recording's final pass, an import, finishing an interrupted recording) its own task, `biz.simplon.notetaker.finish.<uuid>`, from the wildcard in `BGTaskSchedulerPermittedIdentifiers`. Each identifier is registered (`BGTaskScheduler.register`) just before its request is submitted, as continued-processing tasks may: submitting one without a launch handler ends the app. It is submitted with the `.fail` strategy: started now or not at all. A request that is no longer needed when the job ends is cancelled.
  - A short background task (`beginBackgroundTask`) holds each job from its start: until the system task runs, and where there is none (the simulator, or Stop on the Lock Screen with the app in the background).
  - **Stop on the Lock Screen:** iOS grants a continued-processing task only to an app in front, so finishing has about 30 seconds, too short for a long recording (seen on an iPhone: 24 minutes of recording stood still at 50% for half an hour, until the app was opened). A job reports what keeps it running (`BackgroundJob.onSupport`: `.asked`, `.granted`, `.brief`, `.over`). At `.over`, just before the app is suspended, the Lock Screen says "De opname is nog niet klaar. Open Notulist om af te ronden." instead of showing a bar that doesn't move, and a notification says the same (`PauseWarning.warnUnfinished`). Opening the app goes on with it. Only a stopped recording's final pass says so; an import waits silently.
  - **Progress is passed on once per percent** (`SessionHost.onSpeakerProgress`). The speaker engine reports every two seconds of audio, and each report made the page's whole transcript again (about 25 ms in the simulator for 24 minutes), so the app kept working off old progress after the work was done, and "De opname is klaar" waited for that.
  - A queue of jobs (three files shared at once) is held all the way: each job ends only once the next one's system task has started or been refused (`BackgroundJob.started`, at most 5 s), so its task keeps the app running while the next is asked for. If the next is refused (the app is in the background, or there is no room for a second task), it takes over the task of the one before (`takeOver`): retitled, its progress going on from where it was. **To check on a device:** whether a second request is accepted while one runs, in the foreground and in the background.
  - A job begins before the engines load (that takes a while at launch), unless the models aren't there yet.
  - Its progress goes forward the whole time: after Stop, the last words (the part left at Stop), then the speakers; when an interrupted recording is finished, the transcription, then the speakers.
  - The title says what is done ("Opname afronden", "Geluidsbestand uitschrijven"), never a recording's title.
  - If the system ends the task (or the person stops it), the work is not cancelled: it stands still while the app is suspended and goes on when it comes back, and asks for a new task then. If the app is killed meanwhile, an import stays `importing` and a stopped recording interrupted; both are taken up on the next launch, as on the Mac.
  - **Trade-off:** a task ended halfway may do part of its work again on the next launch. That costs time, never text, and it is rare enough to leave the core as it is.

### Heat, battery and memory
- **Heat:** the host watches `ProcessInfo.thermalState`. Measure first. If the live pass costs too much at `.serious`, the live pass slows down: the open utterance is transcribed again less often.
  - `CoreConfig::live_interval_ms` (2 s) sets that now, for a whole recording. Changing it during a recording needs a core setter, like `set_vocabulary`, and the resume tests must cover it.
  - Capture, final passes and the journal never slow down or stop. Live text only lags (ADR 0004).
- **Memory:** measure the peak of a one-hour recording (live, then final pass) and of a one-hour import on a device; on the Mac the spike peaked at about 655 MB. The increased-memory-limit entitlement (`com.apple.developer.kernel.increased-memory-limit`) is added only if the numbers need it.
- **Battery:** measured with the same one-hour recording, screen locked: percent used and thermal state over time.

### Downloading the models
- The setup screen says how large the download is (about 0.5 GB). On mobile data it asks first ("Wachten op wifi" or "Toch downloaden"), and waiting starts it once there is wifi that doesn't count data. On wifi that saves data (Low Data Mode, or a phone's hotspot) it asks too, but offers "Later" instead of waiting, which wouldn't help there. The screen stays on while it downloads.
- If the download fails at any time after the app went away during it (also seconds after the return), it starts again once, with the app in front and the network known, a second after the return so the network is the one of now (and not if the app has left again by then). On mobile data or wifi that saves data it asks first, as the button does; with no network it waits for one. One flag for the app (`AppModel.downloadLeftBehind`), so several windows (later, on an iPad) wouldn't each restart it (mockup 4).
- **Known limit:** only the start is checked. A phone that leaves wifi halfway goes on over mobile data, because FluidAudio's download session can't be told otherwise.

## Evidence
`docs/release/base-iphone.md` (like `base-m1.md`) has the commands, the result tables and the checklist for what a person does by hand. Measured so far, on an iPhone 17 Pro, with files and the app in front:
- **an hour's import** takes 50 s (77× real time) on the Neural Engine, with the Mac's accuracy (7.87% WER), and peaks at 1.2 GB of memory; three hours take 199 s and peak at 1.4 GB;
- **an hour's recording** at real time never ran more than 0.4 s behind, and stayed at 600 to 650 MB; it was ready 76 s after Stop, with a peak of 1.1 GB;
- **killed** five times, during a recording and while finishing it: the text is identical;
- **the GPU** is out: with speech recognition on it, all six imports failed for lack of memory or address space, three of them ending the app.

Still to measure before TestFlight:
- speed and peak memory of importing the FLEURS-nl hour on an older phone (an A17 Pro or A18 iPhone);
- a one-hour live recording with the screen locked, on the older phone too: battery, thermal state, peak memory, and WER against the Mac on the same audio, in both audio session modes;
- the crash tests of `docs/release/crash-safety.md` that are left: a call during a recording, a full disk;
- the `BGContinuedProcessingTask`: that it is accepted with only `audio` in `UIBackgroundModes` (otherwise `processing` is added), its progress on the Lock Screen, and a queue of three shared files with the phone locked;
- the Live Activity: Pause, Stop and "Verder opnemen" from the Lock Screen after a call, with the app in the background; and whether the system shows the `BGContinuedProcessingTask`'s progress next to it.

`apple-eval` is a Mac command-line tool, so the app measures itself, in Debug builds only (`MeasurementProbe`, `MeasuringRun`), through its own import and recording:
- `eval/ios/measure.sh` runs an import or a recording of a file and brings back a JSON report;
- `eval/ios/pull.sh` brings back a recording made by hand with `-Measure YES`;
- `eval/crash/ios-kill-runs.sh` does the kill runs. On an iPhone and the simulator they pass, as does the full-disk run on the simulator (`docs/release/crash-safety.md`, "Runs on iOS").

The parity reference (88 segments, 907 words) also runs on the iOS simulator, as SttKit's `roundTripMatchesRustHost`: a third host.

## Consequences
- **Nothing on the Mac changes,** but for two decisions above: the calendar applies to every recording, and a Stop while the recording starts is honoured. The macOS-only code is gated, not changed. The Mac app, its tests and `release.sh --unsigned` stay as they are.
- **CI builds and tests for iOS too:** the iOS Rust targets, SttKit and NoteTakerUI on the iOS simulator, and the iOS app unsigned, with its Live Activity extension. An xcframework without iOS slices fails the build instead of being skipped.
- **Copy that says "Mac"** gets a wording for any device ("op dit apparaat"), or a version per platform where the Mac's text should stay. `scripts/check-strings.py` covers the iOS catalogs.
- **Two libraries for people with a Mac and an iPhone,** unless they turn on sync (ADR 0012). Without it, export moves a recording's text or its sound, not a whole recording with its speakers and words.
- **The transcript text** is a read-only `UITextView` with TextKit 2 next to the Mac's `NSTextView` (`ParagraphText`); its highlights are rendering attributes, as the Mac's are temporary ones. What isn't AppKit (the attributed string, word places, `TextHighlight`) is shared code (`ParagraphContent.swift`), so both views and `HighlightTests` use it, and the fix flow later adds selection to the same view.

## Next steps (not in v1)
- The fix flow on iOS: selection in the text, `FixView` in a sheet or popover, `give_words`.
- Suggestions on iOS: `showsSuggestions` on, with the cards, the word-list suggestions and "Zoeken in alle opnames".
- Sync between devices: ADR 0012.
- A Share extension, to import a sound file or add a document's words from another app.
- An Action button control (and a Control Center control) to start a recording.
- The App Store, after TestFlight.
