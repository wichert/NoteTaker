# Our own recordings

Put meeting and interview recordings here, with a reference transcript, in the same TSV layout as FLEURS. Both benchmarks then run on them unchanged.

```
recordings/
  audio/        meeting-01.wav, interview-03.wav, ...
  test.tsv      one line per recording, tab-separated: id <TAB> file <TAB> reference text <TAB> (anything)
```

- **Apple benchmark (`apple-bench`):** takes any format AVFoundation reads (m4a, wav, 44.1/48 kHz) and resamples to 16 kHz itself.
- **ONNX benchmark (`stt-bench`):** needs 16 kHz mono WAV. Convert with:

  ```sh
  afconvert -f WAVE -d LEF32@16000 -c 1 meeting-01.m4a audio/meeting-01.wav
  ```

- **Without reference text:** leave the third column empty. You still get speed, segment timings and the transcripts, but no WER.
- **Long meetings:** each recording runs as one long stream through the core, like the `concat` test. Leave out `--direct` for recordings over about 20 minutes: transcribing a whole file in one pass needs far more memory.
