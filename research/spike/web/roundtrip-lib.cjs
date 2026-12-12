// Shared by the Node and browser hosts. The fake engine lives in JS, as a real adapter would.
function fakeAsr(n) {
  const secs = n / 16000, k = Math.ceil(secs * 3), step = secs / Math.max(k, 1), tokens = [];
  for (let i = 0; i < k; i++) tokens.push({ text: i % 2 === 0 ? '▁woord' : 'en.', start: i * step, end: (i + 1) * step, confidence: 0.9 });
  return { kind: 'SentencePiece', tokens };
}
function run(WasmCore, syntheticAudio, minutes, host) {
  const audio = syntheticAudio(minutes * 60, 42);
  const core = new WasmCore(undefined);
  let jobs = 0, finals = 0, words = 0, pushes = 0;
  const handle = outs => {
    const q = [...outs];
    while (q.length) {
      const o = q.pop();
      if (o.type === 'RunAsr') { jobs++; q.push(...core.submitAsr(o.job.job_id, fakeAsr(o.job.end_sample - o.job.start_sample))); }
      else if (o.type === 'SegmentFinalized') { finals++; for (const s of o.segment.sentences) words += s.words.length; }
    }
  };
  const t0 = performance.now();
  for (let i = 0; i < audio.length; i += 320) { handle(core.pushAudio(audio.subarray(i, i + 320))); pushes++; }
  handle(core.finish());
  const ms = performance.now() - t0;
  return { host, audio_minutes: minutes, pushes, jobs, final_segments: finals, words, total_ms: ms, us_per_push: ms * 1000 / pushes };
}
if (typeof module !== 'undefined') module.exports = { run, fakeAsr };
