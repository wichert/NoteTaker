# ADR 0004: Recording to one 16 kHz file, a journal for crash recovery

Status: accepted (December 2026)

## Context
M2 adds live recording. A meeting can last hours and is gone if the recording is lost. The app has to survive quitting, crashes and a device that changes mid-recording (a headset is plugged in, AirPods connect). It must also show text while people speak, without falling behind over an hour.

## Decision

### Audio
- While recording, the only audio file is `audio-16k.f32`: 16 kHz mono Float32, appended as the microphone delivers it (`AppendableAudioFile`).
  - Raw samples have no header to finish, so everything written before a crash is readable.
  - A changed input device only changes the resampler in front of the file.
  - Recording on after a crash just appends.
  - The engines read the same file while it grows.
- When the recording ends, it is encoded once to `audio.m4a` (AAC, 16 kHz mono, 32 kbit/s, about 14 MB an hour) for playback and sharing. The `.f32` file stays, as it does for imports, for later reprocessing (corrections, M5).
- **Trade-off:** playback is 16 kHz (wideband speech), not the microphone's 48 kHz. That is plenty for speech, and it avoids a second crash-safe file at the device rate.
  - We checked that a CAF file at the device rate survives a `SIGKILL`.
  - A device-rate master would still need parts per device format, and joining them on resume.
  - That is revisited if people want music-quality recordings.

### Transcription during a recording
- `CoreConfig::live()`: VAD segments, a live pass every 2 s, the final pass per utterance.
- **The live pass covers at most the last 6 s of the open utterance** (`live_window_ms`). Earlier words keep their previous live text; the first second of the window is overlap.
- **Only one live job is outstanding at a time.** The host also skips (`cancel_live`) live jobs whose audio ended more than 2 s before the end of the recording. If the engines fall behind, live text updates less often. Final passes are never skipped.

### Crash recovery
- **Checkpoint:** `Core::checkpoint()` gives the earliest point that is not final yet: the start of the earliest unanswered final job, else of the open utterance. The point is aligned to the segmenter's frame grid, so a resumed core sees the same frames. An utterance that began at a cut in the middle of speech (a long one) is resumed at the first whole frame after the cut, and the checkpoint has the open utterance with it (`Checkpoint.continued`: where it starts, and until where it counts as speech).
- **Journal:** the host appends each final segment and then the new checkpoint to `journal.jsonl` (`journal_segment_line`, `journal_checkpoint_line`).
- **Reading it back:** `read_journal` takes the last complete checkpoint and the final segments before it. A line cut off by the crash is ignored.
- **Resuming:** `Core::resume(config, checkpoint, segments)` continues from there, with the recording's audio from `resume_sample` on.
- **At launch,** a recording still in state `recording` is interrupted. The app selects it and offers two choices:
  - **Doorgaan met opnemen:** record on into the same recording;
  - **Afronden:** final pass over what was captured, with the import settings, so no live passes.
- **Quitting** the app during a recording stops and finishes the recording first.

## Evidence (`apple-eval live` / `resume`, M1 Max)
- **Kill test:** 19 minutes of FLEURS at 10× speed, `SIGKILL` at 5:00, resumed and recorded to the end.
  - Same WER as an uninterrupted run (7.54%), with identical error counts.
  - The journal kept 30 final segments; only the last 6.4 s were transcribed again.
- **Soak test:** one hour at real time. Results in `eval/README.md`.

## Consequences
- **Storage while recording:** about 230 MB an hour for the `.f32` file, the same as an import. Since M7 (`DiskSpace`), the app asks first below 500 MB free and stops a recording, keeping it, below 100 MB. The audio and journal are synced to disk at every checkpoint (`docs/release/crash-safety.md`). Since M7 the journal also keeps the speech detector's state at each checkpoint, so a resumed recording hears speech exactly as an uninterrupted one.
- **Same logic on the web:** the journal format and the resume logic are in the core, so the web app gets the same recovery.
