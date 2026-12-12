# Our own recordings

Meeting and interview recordings with reference transcripts, used to tune and check the app. The audio stays local: it is git-ignored and never committed.

```
eval/recordings/
  audio/        meeting-01.m4a, interview-03.wav, ...
  test.tsv      one line per recording, tab-separated: id <TAB> file <TAB> reference text <TAB> (anything)
```

- Leave the reference text empty if there is none. You still get speed, segments and transcripts, but no WER.
- Speaker reference (for DER) comes in M3, as an RTTM file per recording next to the audio.
