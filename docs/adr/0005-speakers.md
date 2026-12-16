# ADR 0005: Speakers: live labels from the core, final speakers from offline VBx

Status: accepted (December 2026)

## Context
M3 adds who said what. While recording, the text shows "Spreker 1", "Spreker 2" as people speak (mockup 2). Once a recording or import is done, the labels should be as good as we can make them. One person keeps one label for the whole hour. People name speakers ("Naam geven"), merge two that are the same person, and fix a paragraph given to the wrong one.

FluidAudio 0.18.6 offers three speaker systems. Its own AMI SDM numbers:

| System | DER | Models |
|---|---|---|
| Offline VBx (pyannote segmentation, WeSpeaker, PLDA, VBx) | 12.0% | ~22 MB |
| LS-EEND (streaming) | 25.7% | 446 MB |
| Sortformer (streaming, at most 4 speakers) | 34.3% | 240 MB |

## Decision

### Final speakers: offline VBx over the whole recording
- At the end of an import or a recording, the core asks for one `RunDiarization` over all audio. The host runs `OfflineDiarizerManager` on the 16 kHz file and answers with speaker turns.
- **One global clustering** over the whole recording is what keeps a person on one label for an hour. It reads the audio file, so the crash journal needs nothing for it.
- For an import, the host starts diarization at once, alongside transcription, so it adds little time at the end.

### Live labels: embeddings from the host, clustering in the core
- Each final utterance is cut into windows of about 3 s (`speaker_window_ms`). The core asks the host to embed them (`RunEmbedding`; the host uses `embedSpans`, the same 256-d WeSpeaker model as VBx, so there is no extra model).
- The core keeps running centroids, one per speaker. A window joins the most similar centroid (cosine). It starts a new speaker when no similarity reaches `speaker_threshold` and the window is at least `speaker_min_new_ms` long. The logic is in Rust, so the web app gets it too.
- **Embeddings are applied in utterance order**, and an utterance is applied only when no earlier final ASR job is still open. A resumed recording therefore labels exactly as an uninterrupted one would. The checkpoint carries the centroids (`resume_with_speakers_matches_an_uninterrupted_run`).
- With live labels on, `SegmentFinalized` waits for the utterance's labels, so final text never changes speaker afterwards while recording.

### From live labels to final speakers
- The final clusters are matched to the live labels by overlap (Hungarian assignment). Unmatched clusters get the lowest free numbers.
- **Then the speakers are numbered 1, 2, 3… in the order in which they first speak**, so they read 1, 2, 3 down the page.
  - Without this, live labels that the final pass drops would leave gaps: four people as "Spreker 1, 4, 5, 6".
  - A speaker the live labels missed would also get the next free number, so "Spreker 3" could speak before "Spreker 2".
  - **Trade-off:** the numbers can differ from those shown while recording. The final speakers still follow the live ones (the matching above). Only the numbering changes.
- **Words get speakers, not utterances.** Each word takes the speaker whose turn overlaps it most, else the nearest turn. Sentences split where the speaker changes, and paragraphs start at a change of speaker.

### Data, editing and export
- Transcript schema v2: `Sentence.speaker`, `Transcript.speakers` (`id`, optional `name`). v1 still reads, without speakers.
- Naming, merging and moving a paragraph to another (or a new) speaker are core functions on the transcript (`transcript_rename_speaker`, `transcript_merge_speakers`, `transcript_set_speaker`). The app only calls them, saves, and registers undo.
- A name another speaker already has is not applied directly. The app asks "Is dit dezelfde persoon?": merge, or keep two people with the same name.
- Exports name the speaker: before each paragraph (text, Markdown in bold), as a `Name: ` prefix at a change of speaker (SRT, VTT).

### Configuration
- `speakers` (final pass) and `live_speakers` (live labels) are off by default, so the parity reference (88 segments, 907 words) is unchanged. `CoreConfig::import()` turns on `speakers`, and `live()` turns on both.

## Consequences
- The speaker models (~22 MB) are part of the first download. Existing installs see the setup screen once more.
- Finishing a recording now includes diarization: "Sprekers herkennen…" after Stop.
- Live labels can show a speaker that disappears after Stop (a short window that matched no one). The final pass decides, and the numbers after it may differ from those seen live.
- Overlapping speech gets one speaker per word.

## Measurements
See `eval/README.md`, "Speakers (M3)".
