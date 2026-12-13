# A one-hour recording on a base M1 with 8 GB (M7)

M7 is done when a one-hour recording works on a base M1. There was no base M1 to test on, so this approximates it on an M1 Max with 64 GB: what the app uses, measured, then set against what a base M1 has. The checklist at the end is for a real base M1.

## What differs

| | M1 (base) | M1 Max (measured) | Matters for |
|---|---|---|---|
| Neural Engine | 16 cores | 16 cores, the same | speech recognition, speech detection, speakers |
| CPU | 4 performance + 4 efficiency cores | 8 + 2 | the app's own work: about 7% of one core while recording |
| GPU | 7–8 cores | 32 | Core ML layers that don't run on the Neural Engine |
| Memory | 8 GB | 64 GB | all of the app, the language model, macOS and other apps |
| Memory bandwidth | 68 GB/s | 400 GB/s | the language model's speed |

## Measured: the FLEURS hour, recorded at real time

`apple-eval live --speed 1 --suggest`: 64.2 minutes recorded as from a microphone, then Stop, then the suggestion pass. A Release build of the app ran alongside, at minutes 16–19 and 27–30.

| | |
|---|---|
| Backlog | **flat**: 0.1 s at every two-minute mark, 0.5 s at most there (during a build), 1.2 s at most overall. 1,294 live passes, none skipped |
| Memory while recording | **773–806 MB** physical footprint (what Activity Monitor shows), flat from the second minute to the last. 120–460 MB resident |
| Memory peak | **1,216 MB**, after Stop, while the speakers are told apart |
| CPU | 271 s for 64.2 min of audio: **7% of one core** |
| Neural Engine work | 214 s of speech recognition and detection for 3,851 s of audio (5.6%) |
| After Stop | **23 s** to ready: the last words, the speakers, the `.m4a` |
| Suggestions | **127 s** (124 s in the language model); 48 kept |
| Language model memory | the Mac's memory in use rose by **1.4 GB** while it ran. The model runs in a system process, not in the app |
| Final text | 7.86% WER, the same as an import of the file |

## Measured: on the efficiency cores only

The first 110 FLEURS utterances (20.8 min), at real time, run with `taskpolicy -b`: background priority, which on Apple Silicon keeps the app's CPU work on the two efficiency cores. That's a pessimistic stand-in for a base M1's CPU, which has 4 performance cores as well.

| | Efficiency cores only | Unrestricted (the hour) |
|---|---|---|
| Backlog | 0.1–0.5 s at every two-minute mark; **15 s once**, between two marks, caught up by the next | 0.1–0.5 s, 1.2 s at most |
| Live passes | 420, 3 skipped while behind (the live text updated less often; the final text doesn't depend on them) | none skipped |
| CPU | 205 s for 20.8 min: 16% of one (slower) core | 7% |
| Memory | 654–658 MB footprint while recording, 931 MB peak | 773–806 MB, 1,216 MB |
| After Stop | **51 s** to ready | 23 s |
| Final text | 7.55% WER | 7.86% (over the whole hour) |

## Against a base M1 with 8 GB

- **Memory: fits.**
  - At the worst moment, the suggestion pass right after Stop, the app's 1.2 GB peak and the language model's 1.4 GB together come to about 2.6 GB.
  - While recording, it's 0.8 GB, flat over the hour: no growth that a longer recording would run into.
  - macOS with a browser and a video call commonly takes 4–5 GB of an 8 GB Mac, so the suggestion pass may push some memory into compression for a minute or two, but not into trouble.
  - Apple Intelligence, and so the language model, is supported on 8 GB M1 Macs.
- **Keeping up while recording: yes, with a wide margin.**
  - The models run on the Neural Engine, which is the same on both chips. They used 5.6% of real time.
  - The app's own CPU work is 7% of one core, against 8 cores on a base M1. Even with the app held to the two efficiency cores, it kept up, with one 15-second hiccup.
- **After Stop: seconds, not minutes.** About 25 s here, most of it the Neural Engine. On the efficiency cores only it took 51 s for 21 minutes of audio. With a GPU 4× smaller as well, allow a couple of minutes for an hour.
- **Suggestions: slower, and they don't block anything.** The language model is limited by memory bandwidth (68 against 400 GB/s), so the suggestion pass may take several times the 2 minutes measured here. It runs after the recording is ready, and the transcript can be read and edited in the meantime.

**Verdict:** a one-hour recording should work on a base M1 with 8 GB. Nothing grows with the length of a recording except the files on disk (about 250 MB an hour). This remains to be confirmed on the machine itself.

## Checklist for a base M1 (8 GB)

On the published DMG, with the speech models downloaded (Notulist does it at first launch):

1. Open Activity Monitor (Memory tab) and Notulist side by side. Optionally also a browser with a few tabs, as a normal working Mac would have.
2. Record for an hour: a podcast or video played through the speakers is fine. Every 10 minutes, note:
   - Notulist's Memory in Activity Monitor (expected: under 1 GB);
   - whether the live text keeps up with speech (it should lag by a second at most);
   - the Memory Pressure graph (expected: green).
3. Press Stop and time it until the transcript is ready (expected: under a minute).
4. Wait for the suggestions; note how long they take and whether the Mac stays usable meanwhile.
5. Check that the transcript is complete to the end, and that playback works from start to end.

Report the notes back. If memory goes over 2 GB while recording, or the live text falls behind, that's a bug.
