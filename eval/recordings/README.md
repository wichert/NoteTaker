# Our own recordings

Meeting and interview recordings with reference transcripts, used to tune and check the app. The audio stays local: it is git-ignored and never committed.

```
eval/recordings/
  audio/        meeting-01.m4a, interview-03.wav, ...
  test.tsv      one line per recording, tab-separated: id <TAB> file <TAB> reference text <TAB> (anything)
  documents/    per recording, its documents: documents/meeting-01/agenda.pdf, ...
```

- Leave the reference text empty if there is none. You still get speed, segments and transcripts, but no WER.

## Word list (for the term hit rate)

`eval/recordings/words.txt`: the names and jargon of your recordings, one per line. Other ways the word gets written or said go after a `|`, separated by `|` too:

```
# people
Anna de Vries
Simplon
FluidAudio | fluid audio | Fluid Audio
Notulist | notulist
```

- Write each term exactly as it should appear: case and hyphens count.
- An alternative is replaced without listening again, so only list what can mean nothing else. For a term that merely sounds alike, no alternative is needed: those are checked against the audio.
- Lines starting with `#` are comments.

Run without and with the list, and compare:

```bash
E=apps/apple/Tools/apple-eval/.build/release/apple-eval
R=(--tsv eval/recordings/test.tsv --audio-dir eval/recordings/audio)
$E fleurs $R --out eval/results/recordings-none.jsonl
$E fleurs $R --out eval/results/recordings-words.jsonl --vocabulary eval/recordings/words.txt
python3 -I eval/vocab.py hits --list eval/recordings/words.txt eval/results/recordings-{none,words}.jsonl
python3 -I eval/wer.py eval/results/recordings-words.jsonl
```

## Documents (for words from documents)

A meeting's agenda, papers and invitation go in `eval/recordings/documents/<id>/`, one folder per recording id. They are private like the audio: git-ignored and never committed. Any format the app reads works (PDF, Word, OpenDocument, RTF, e-mail, HTML, text, pictures).

`apple-eval terms` makes word lists from them, and `eval/vocab.py coverage` counts the names that a run without a list missed and that the documents contain. See "Words from documents" in `eval/README.md`:

```bash
$E terms eval/recordings/documents/meeting-01/* --out eval/results/docs/meeting-01-rules.txt --text eval/results/docs/text
```

## Who speaks when (speaker reference, for DER)

Per recording, one label file in `eval/recordings/speakers/`, named after the recording's id: `meeting-01.txt` or `meeting-01.rttm`. Either format works; `eval/der.py` reads both.

**Simple text file**, one line per stretch of speech:

```
# start  end    name
0:00.0   0:12.4 Anna
0:12.9   0:31.0 Jan de Vries
0:30.2   0:33.5 Anna
1:02:10  1:02:15 Pieter
```

- Times in seconds (`72.5`) or as `m:ss` / `h:mm:ss`, with or without decimals.
- The name is the rest of the line, so it may contain spaces. Use the same spelling throughout a recording; the names themselves don't matter, only which stretches belong together.
- Overlapping lines are fine where people talk at the same time.
- Start and end within about a quarter of a second is enough: DER ignores 0.25 s around every boundary.
- Tab-separated works too. An easy way to make one is Audacity: select a stretch, add a label (Ctrl/Cmd+B) with the speaker's name, and export with *File → Export → Export Labels*. Rename the file to `<id>.txt`.

**RTTM** (from other tools): `SPEAKER <id> 1 <start> <duration> <NA> <NA> <name> <NA> <NA>`, with `<id>` the recording's id.

Score a run against them:

```bash
python3 -I eval/der.py eval/recordings/speakers eval/results/<run>/rttm   # matched by recording id
python3 -I eval/der.py eval/recordings/speakers/meeting-01.txt hyp.rttm    # one recording
```

You don't need to label a whole recording. To label only part of it, add a UEM file (`<id> 1 <start> <end>`, in seconds) and pass `--uem`. Only that part is scored.
