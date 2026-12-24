# Notulist on an iPhone: what is measured, and how (ADR 0011)

ADR 0011 asks for numbers from a phone before TestFlight: speed, memory, battery, heat, and what happens when the app is killed or called away. This page has the commands, the result tables and the checklist.

**Files are measured on an iPhone 17 Pro; nothing with the microphone, the screen locked or on battery is yet.** A table says "not measured yet" until a run on a phone fills it. The simulator's numbers, at the end, are this Mac's, not a phone's.

## The phone

| | |
|---|---|
| Phone for the first runs | iPhone 17 Pro, iOS 27.3 |
| What ADR 0011 asks for | an A17 Pro or A18 iPhone |

The iPhone 17 Pro is newer than that, so its numbers say less about the slowest phones Notulist runs on. Repeat at least the import and the hour with the screen locked on an older one.

## Measuring mode

Only in Debug builds, and only when the app is launched with these arguments. The TestFlight build doesn't have it (`scripts/check-release-ios.sh` checks).

| Argument | What |
|---|---|
| `-Measure YES` | samples every recording, final pass and import into `measurements.jsonl` in the recording's folder |
| `-MeasureRun import\|live` | a run without a tap: imports a file, or records it as the microphone; then writes `Documents/measure/<run>-<time>.json` |
| `-MeasureAudio FILE` | the run's audio |
| `-MeasureReference FILE` | its text, so `eval/wer.py` can score the report |
| `-MeasureSpeed X` | `live` only: X × real time (default 1) |
| `-MeasureComputeUnits ane\|gpu` | speech recognition's encoder on the Neural Engine (the default, as in the app) or the GPU |
| `-AudioSessionMode default\|measurement` | the audio session's mode, for recordings with the real microphone |
| `-FinishInterrupted YES` | finishes interrupted recordings at launch, as "Afronden" does |
| `-LibraryFolder NAME` | a library of its own, in the app's Documents, with its own "context used last" |
| `-EmptyLibrary YES` | empties that library first; only a folder inside Documents, never the app's own library |

- **A sample** is taken every 10 seconds and at each change: start, pause, interruption, Stop, the speaker pass, the end, going to the background and back, heat, battery. It has the seconds recorded, the backlog (recorded but not yet transcribed), memory, thermal state, battery, and whether the app is in the background.
- **Relative paths** start in the app's Documents.
- **The arguments hold until the app ends.** Opening it from the Home Screen brings back the same app if it still runs, with a file for its microphone. So the scripts end the app when they are done, also when they fail. If one can't, it says so: close the app on the phone then.
- **The screen stays on** during a run without a tap (`-MeasureRun`, `-FinishInterrupted`). Not during a recording made by hand.
- **Peak memory** is the highest since launch, so it includes loading the models. The largest sample is the highest of the 10-second samples.

## Getting ready

1. Connect the iPhone, unlock it, tap "Trust" and turn on Developer Mode. `scripts/ios-device.sh` prints its UDID, or says what is missing. With more than one phone: `IOS_DEVICE=<udid or name>`.
2. `make ios-device` builds a Debug build, signs it for the team and installs it. Xcode may make a development profile in the team's developer account.
   - It is built **with the optimizer**, as the TestFlight build is. Without it the Swift parts (audio conversion, telling speakers apart) are much slower, and the numbers say nothing about the app. A report says how the app was built (`optimized`), and the summary shows it: don't fill in a table from one built without.
   - It stops when the app is open with a recording being made or transcribed, because installing ends the app. So do the scripts. `FORCE=1` (or `--force`) goes on anyway.
3. The models: open the app and download them, or give the first run `--copy-models`, which copies this Mac's.
4. For a run with a file: unlock the phone, and keep Notulist in front and the phone unlocked. The app keeps the screen on by itself. The GPU can't be used in the background, and `live` with a file doesn't use the microphone, so nothing keeps the app running once the screen locks.
5. For battery: no cable. The phone can be reached over the network once it is paired. While it charges, no % per hour is given.

**Never use `devicectl … copy to --remove-existing-content` on the app.** It empties the app's whole folder, with its recordings, contexts and models, not only the destination. The scripts never use it. The app empties its test libraries itself (`-EmptyLibrary YES`): `measure-library` and the kill runs' `crash/…` before each run.

Libraries of runs made before that (`measure-library-<time>`, about 250 MB for an hour) stay until they are emptied, one at a time:

```bash
xcrun devicectl device process launch --device "$(scripts/ios-device.sh)" --terminate-existing \
  biz.simplon.notetaker -- -LibraryFolder measure-library-<time> -EmptyLibrary YES
```

Then close the app on the phone: it has that empty library open.

## The commands

```bash
# Import: the FLEURS hour, on the Neural Engine and on the GPU
eval/ios/measure.sh import --audio fleurs-hour --units ane --copy-models   # --copy-models: the first time
eval/ios/measure.sh import --audio fleurs-hour --units gpu                 # ends the app (The GPU, below)

# An hour recorded at real time, from a file
eval/ios/measure.sh live --audio conversation-60m

# Kills (docs/release/crash-safety.md)
eval/crash/ios-kill-runs.sh

# By hand, with the real microphone: launch, record, then copy the recording back
xcrun devicectl device process launch --device "$(scripts/ios-device.sh)" --terminate-existing \
  biz.simplon.notetaker -- -Measure YES
eval/ios/pull.sh list
eval/ios/pull.sh latest        # or the recording's ID
```

- `measure.sh` makes the FLEURS hour once, copies audio and reference to the phone, waits for the report, copies it to `eval/results/ios/` and prints the summary and the WER.
- `pull.sh` copies a recording to `build/ios-pull/<ID>/` and prints its row for the table under "An hour with the screen locked".
- With `--simulator`, all three scripts use a simulator.

`eval/README.md` has the options.

## Results on an iPhone

On an iPhone 17 Pro (12 GB of memory) with iOS 27.3, 18 December 2026. Files only, with the app in front and the phone charging at 90%, so there is no battery figure. One run each, unless it says otherwise.

### Importing

| | FLEURS hour (64.2 min) | `conversation-10m` (10.0 min) | Three hours (180.2 min) |
|---|---|---|---|
| Whole import | 50.2 s: 76.8× real time | 8.6 s: 70.0× | 199.3 s: 54.3× |
| Transcription | 48.9 s: 78.8× | 8.3 s: 72.7× | 195.7 s: 55.2× |
| Speakers, alongside it | 29.2 s | 4.8 s | 117.7 s |
| Memory: peak, largest sample | 1,183 MB, 1,110 MB | 1,107 MB, 640 MB | 1,449 MB, 1,397 MB |
| Thermal state | nominal | nominal | fair; serious at the very end |
| WER | 7.87% | 11.86% | not scored |

- The three hours are `conversation-60m` three times over.
- **A second run of the FLEURS hour,** on a phone already warm ("fair"), took 57.7 s (66.7×), with the same text and a peak of 1,174 MB.
- **Loading the models** took 13.8 to 16.3 s the first time after an install, and 11.7 s, 9.6 s and 3.8 s with the encoder on the GPU. Otherwise 0.3 to 0.5 s.
- **Most of the memory is for telling speakers apart.** It drops to about 630 MB once that is done, and grows with the length: the peak is 270 MB higher for three hours than for one.

To compare: `apple-eval concat` transcribes the FLEURS hour on an M1 Max at 59.6× real time, with 7.86% WER (`eval/README.md`).

### The GPU

**Speech recognition doesn't run on the GPU in this app: six imports out of six failed**, of 10 and of 64 minutes. On the Neural Engine every import worked.

- **The first three** couldn't open the app's own converted sound: `ENOMEM`, for 38 MB as for 246 MB, while the app used less than 300 MB. The app mapped that file into memory whole. It now reads it piece by piece (`RawAudioFile`), as it always read a recording's.
- **The other three, with that change,** got as far as transcribing, and then the app was ended (`SIGABRT`). Twice Metal couldn't get a heap for the model (`MPSGraph`, `createMemrefHeap`); once the Rust core couldn't get memory.

So with the model on the GPU there is hardly any memory, or room in the app's address space, left to hand out. We didn't find out which, or whether an entitlement for more (`com.apple.developer.kernel.extended-virtual-addressing`) would help. It isn't worth it: the Neural Engine does an hour in 50 s, uses less power, and works in the background. The app uses only that (ADR 0011).

Reading piece by piece costs nothing on the Neural Engine: the FLEURS hour took 50.6 s (76.1×) after the change, with the same text and a peak of 1,174 MB.

### Recording an hour from a file, at real time

| | `conversation-60m` (60.1 min) |
|---|---|
| Largest backlog | 0.4 s |
| Stop to ready | 75.9 s: the last words 0.1 s, speakers 22.7 s, then `audio.m4a` about 53 s |
| Memory while recording | 600 to 650 MB |
| Memory: peak, largest sample | 1,125 MB, 1,055 MB, both while telling the speakers apart |
| Thermal state | fair for the first 13 minutes (after the kill runs), then nominal |
| WER | 11.27% |

The 53 s were put down to making `audio.m4a`, but probably were not: for 24 minutes the encoder took about a second. The likely cause is that the app was still working off the progress of telling the speakers apart, which came every two seconds of audio. It now comes once per percent. **To measure again.**

### An hour with the screen locked, with the microphone

| Track | Wall time | Recorded | Battery | Thermal | In the background | Memory | Backlog max | End |
|---|---|---|---|---|---|---|---|---|
| recording | not measured yet | | | | | | | |

### Audio session mode

The same audio, played through a loudspeaker to the phone in the same place, once in each mode.

| Mode | WER |
|---|---|
| `default` (the app's) | not measured yet |
| `measurement` | not measured yet |

### Kills

Five kills, during a recording and while finishing it, and the text came out identical: `docs/release/crash-safety.md`, "Runs on iOS".

## Checklist: what only a person with the phone can do

Launch with `-Measure YES` (above), and copy each recording back with `eval/ios/pull.sh`. Done so far: only a declined call (part of 2), on an iPhone 17 Pro on 2026-12-24.

1. **An hour with the screen locked.** No cable, start recording, lock the phone, put it on the table. After an hour: Stop, and wait until it is ready. Check:
   - the text runs to the end;
   - `pull.sh` shows about an hour in the background, with samples throughout;
   - battery per hour, thermal state, memory and backlog, for the table above.
2. **A call during a recording.** Lock the phone and call it. Once answered and once declined. Check:
   - the recording pauses, and the Lock Screen says "Gepauzeerd tijdens een gesprek";
   - it goes on by itself within a few seconds after the call, with the phone still locked. Both with the app in front when the phone was locked, and with another app in front. The device's log says "Active again in the background, sharing the sound with other apps" (subsystem `biz.simplon.notetaker`);
   - if it stays paused, a notification says so within some 5 seconds, and opening the app lets it go on;
   - "Pauze", "Verder opnemen" and "Stoppen" on the Lock Screen work after the call, without unlocking. If "Verder opnemen" has to open the app, it goes on recording there.
3. **AirPods during a recording.** Connect them, speak, disconnect them. The recording goes on both times, with at most a short gap.
4. **Leaving the app while it finishes.** Stop after at least ten minutes, then go to the Home Screen and lock the phone. Check:
   - the system accepts the background task and shows its progress ("Opname afronden"). If not, `processing` may be needed in `UIBackgroundModes`;
   - whether that progress is on the Lock Screen next to our Live Activity. If so, ours ends at Stop instead (ADR 0011);
   - "De opname is klaar" comes by itself.

   Then again with at least half an hour, and Stop on the Lock Screen without unlocking. iOS gives that about 30 seconds. Check:
   - either "De opname is klaar" comes, or the Lock Screen changes to "De opname is nog niet klaar" with "Open Notulist om af te ronden.", and a notification says the same. Never a bar that stands still;
   - opening the app finishes it, and the notification goes;
   - with Stop in the app, "Je kunt Notulist gerust verlaten" appears under the progress.
5. **Three shared files with the phone locked.** Share three sound files with Notulist, then lock the phone. All three are done without opening the app again. Use long ones, and look in the phone's crash logs for `Note Taker.cpu_resource`: iOS notes an app that uses more than half a processor core for three minutes. With the app in front it did nothing about it (seen once, in a recording at 20× speed). Whether it ends the app in the background isn't known.
6. **A second background task while one runs.** In the same test: whether the system takes the second file's request, with the app in front and in the background. If it refuses, the running task is renamed and goes on with the next file.
7. **Audio session mode.** Record the same ten minutes twice, with `-AudioSessionMode default` and `-AudioSessionMode measurement` after `-Measure YES`. `measure.sh --mode` doesn't answer this: it plays a file, not the microphone. Score each with the WER commands below, and fill in the table.
8. **Memory.** If the system ends the app during a run, `measure.sh` says "the app ended without a report"; the phone's crash logs say why. Only if an hour's recording or import runs out of memory does the app ask for more (`com.apple.developer.kernel.increased-memory-limit`). Judge this on the phone with the least memory.

### WER of a recording made by hand

Play `eval/data/mls-nl/conversation-10m.wav` to the phone, then, with the recording's ID:

```bash
R=build/ios-pull/<ID>
python3 -I - $R/transcript.json eval/data/mls-nl/conversation-10m.json > $R/score.json <<'PY'
import json, sys
t, ref = (json.load(open(p)) for p in sys.argv[1:])
hyp = " ".join(w["text"] for s in t["segments"] for se in s["sentences"] for w in se["words"])
json.dump({"ref": " ".join(u["transcript"] for u in ref["utterances"]), "hyp": hyp, "audio_s": 0}, sys.stdout)
PY
python3 -I eval/wer.py $R/score.json
```

For the Mac's text of the same sound, turn the audio into a file and import it in the Mac app: `ffmpeg -f f32le -ar 16000 -ac 1 -i $R/audio-16k.f32 $R/audio.wav`.

## Simulator runs: this Mac's numbers, not a phone's

Made on 18 December 2026 on the iPhone 18 Pro simulator (iOS 27.3), to check that the measuring works. They say nothing about speed, battery or heat on an iPhone: the simulator runs on the Mac's processor, without the Neural Engine, and knows no battery. The simulator's build has no optimizer either, and the memory of `live` had the whole file in it (37 MB), which a microphone doesn't; the app now reads it bit by bit.

`conversation-10m.wav` (10.0 min), `eval/ios/measure.sh --simulator`:

| Simulator | `import` | `live`, at real time |
|---|---|---|
| Time | 105.4 s: 5.7× real time | 634.1 s |
| Transcription | 105.1 s | largest backlog 6.7 s |
| Speakers | 33.7 s, alongside the transcription | 30.9 s, after the last words |
| Stop to ready | – | 33.5 s, of which 2.6 s for the last words |
| Loading the models | 3.8 s | 1.9 s |
| Memory: peak, largest sample | 626 MB, 217 MB | 566 MB, 545 MB |
| WER | 11.92% | 11.92% |

The GPU, the `measurement` mode and the FLEURS hour's import were not run on the simulator.
