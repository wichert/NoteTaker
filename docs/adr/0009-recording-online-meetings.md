# ADR 0009: Recording an online meeting: the microphone and the Mac's sound, mixed

Status: accepted (December 2026)

## Context
People hold online meetings on the same Mac they take notes on, for example Google Meet in a browser. A recording made with the microphone alone (ADR 0004) misses the others:
- with headphones, the microphone doesn't hear them at all;
- through the speakers, it hears them faintly, with the room's echo.

The other side of the meeting is the sound the Mac plays. macOS 14.2 and later can record it with a Core Audio process tap. Recording it needs the "system audio recording" permission, not Screen Recording.

## Decision

### Two sources
- **The Mac's sound** comes from `SystemAudioCapture` (SttKit):
  - It taps all of the Mac's output except Note Taker's own: a `CATapDescription(stereoGlobalTapButExcludeProcesses:)` with our process object, unmuted and private.
  - The tap is read through a private aggregate device on the default output device's clock, with drift compensation on the tap.
  - When the output device changes (AirPods connect), the aggregate device is made again on the new one. The tap stays, so the stream simply continues, as `MicrophoneCapture` does for a new input.
  - We tap everything, not only the browser. It works with any browser or meeting app; Chrome and Safari play from helper processes that would have to be found and followed. **Trade-off:** notification sounds and music that play during the meeting are recorded too.
- **The microphone** is the same `MicrophoneCapture`. Both use `Downsampler`, which averages the channels and resamples to 16 kHz.

### One mixed track
- `MeetingCapture` mixes the two into the one 16 kHz mono stream (`AudioMixer`). Everything after capture is unchanged:
  - `LiveRecording`, the journal and resume;
  - speakers, word lists, fixes, suggestions;
  - the core and its parity reference.
- **The microphone sets the pace.** Each microphone chunk is mixed with as many samples of the Mac's sound, which wait in a small buffer:
  - mixed in once 100 ms is waiting;
  - when the buffer runs short, the rest is silence, and it waits for 100 ms again;
  - beyond 300 ms the oldest samples are dropped, back to 100 ms. This takes up the drift between the two devices' clocks over a long meeting.
- The sum goes through a soft limit: unchanged up to ±0.8, then bending towards ±1.
- **Trade-off:** one track means the speakers are told apart by voice only, as for any recording. Two tracks (you vs. the others) would change the core, the journal and resume. That is revisited if speaker labels in meetings turn out poor.

### The Mac's sound is a bonus
- If the tap can't start, or its stream ends, the recording goes on with the microphone alone. Only microphone errors stop a recording.
- Without the permission, the tap delivers exact silence; macOS has no public way to ask about the permission beforehand. So `MeetingCapture.macSoundHeard` tracks whether any sample that isn't zero has come in. After 30 s without one, the recording screen says the others can't be heard yet, names the setting (Privacy & Security › Screen & System Audio Recording) and opens it.

### In the app
- "Vergadering opnemen" (⇧⌘R) sits next to "Opnemen", in the toolbar and in the empty library.
- `Recording.source` is `.meeting` for such a recording. It is left out for the microphone, so older `recording.json` files read the same. "Doorgaan met opnemen" after a crash uses the recording's source.
- The title is "Vergadering {datum}".
- A meeting recording shows the tip "Met een koptelefoon wordt de tekst beter" (see Echo).
- `NSAudioCaptureUsageDescription` is in `Info.plist`, translated in `InfoPlist.xcstrings`. `scripts/check-release.sh` checks it. No entitlement is needed: the app is not sandboxed.

## Echo
Through the speakers, the microphone also hears the others, a few tens of milliseconds after the tap does, so the mix has them twice. `apple-eval live --echo MS,DB` simulates this: the audio as the Mac's sound, mixed through `AudioMixer` with a copy MS later and DB quieter as the microphone.

Results on all 364 FLEURS-nl test utterances (64.2 min) "recorded" at 10× real time, M1 Max:

| | WER |
|---|---|
| Plain (headphones) | **7.86%** (497 sub, 90 del, 72 ins on 8,384 words), the same as importing the file |
| Echo 40 ms, −12 dB | **8.31%** (+0.45 pt) |
| Echo 40 ms, −6 dB (loud speakers) | **8.58%** (+0.72 pt) |

Echo at a usual level costs less than half a point, so the headphone tip is enough for now. Loud speakers cost about 0.7 pt. If real meetings show more than that, the next step is to take the Mac's sound, which we have, out of the microphone before mixing (echo cancellation). The runs' backlogs (largest 12–18 s) say nothing here: the Mac was building and testing at the same time. Final passes are never skipped, so the WER is unaffected.

## Evidence
- `apple-eval macsound --seconds N` records the Mac's sound through `SystemAudioCapture` and reports its loudness. Launched as an app bundle (`open`), it asks for the permission and records what plays: chimes played with `afplay` came in at −44 dBFS. A bare command-line binary is silently denied and gets only silence. `apple-eval` embeds an `Info.plist` for this.
- With the built-in speakers, the aggregate device's input is a single interleaved stereo buffer: the tap's. With an output device that has inputs of its own (AirPods), the tap's buffers are taken from the end of the list. That ordering still has to be checked on such a device.

## Consequences
- Storage, crash safety and speed are those of a microphone recording: one `audio-16k.f32` file, about 230 MB an hour.
- The person at the Mac is recorded even while muted in the meeting: the microphone recording doesn't know about the meeting's mute button.
- The web app would need its own capture: browsers offer a tab's audio only through screen sharing.
