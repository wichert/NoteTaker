// apple-eval: the app's transcription pipeline on evaluation sets, for eval/wer.py.
//
//   apple-eval concat --tsv T --audio-dir D --out O.json [--gap 1.0] [--limit N] [--models DIR]
//       All utterances, joined with `gap` s of silence, written as one WAV file and imported like a
//       user's file (decode → VAD → final pass). Output: {ref, hyp, audio_s, wall_s, rtfx, ...}.
//   apple-eval join --tsv T --audio-dir D --out O.wav --ref R.json [--gap 1.0] [--limit N]
//       Only concat's joined audio, as a WAV file, and its reference ({ref, audio_s, utterances,
//       bounds}), without transcribing it: the FLEURS hour for eval/ios/measure.sh.
//   apple-eval fleurs --tsv T --audio-dir D --out O.jsonl [--limit N] [--models DIR]
//       Each utterance as its own file. Output: one {id, ref, hyp, ...} line per utterance.
//   apple-eval live --tsv T --audio-dir D --out O.json [--speed 1] [--store DIR] [--kill-after S]
//       The same joined audio "recorded" as from a microphone at `speed` × real time (1: an hour
//       takes an hour): live text, then the final pass. Reports the backlog (audio recorded but
//       not transcribed yet), memory (resident and physical footprint) and CPU time every
//       --report-every seconds (60). With --suggest, also the suggestion pass after Stop. A full
//       disk stops the recording and finishes it, as the app does; --no-space-check leaves out
//       the free-space check, so recording goes on until a write fails. With --kill-after,
//       the process kills itself (SIGKILL) after that many seconds of audio, leaving the
//       recording in --store as a crash would.
//       With --echo MS[,DB] (default 40 ms, -12 dB) the audio is a meeting heard through the
//       Mac's speakers: the Mac's sound mixed (AudioMixer) with the microphone hearing it again
//       MS later and DB quieter. Compare its WER with a plain run (ADR 0009).
//   apple-eval macsound --seconds N [--out F.f32]
//       Records N seconds of the sound this Mac plays (SystemAudioCapture), as a meeting
//       recording would, and reports its loudness; with --out also writes the 16 kHz samples.
//   apple-eval cloud [--remove PREFIX]
//       What sync counts on in iCloud (SyncTransportCheck, ADR 0012), tried on the Development
//       environment, in zones of its own that it removes again. Only as a signed app bundle:
//       run eval/cloud/check.sh. With --remove, only removes the zones the app made with
//       `-ICloudZones PREFIX`.
//   apple-eval resume --tsv T --audio-dir D --out O.json --store DIR [--finish] [--speed 1]
//       Picks up the recording a killed `live` run left in --store, as the app does after a
//       relaunch: records the rest of the audio into it, or with --finish only finishes it.
//   apple-eval diarize --audio A[,B...] --out DIR [--live] [--speed 10]
//       Who speaks when, for eval/der.py. Per file (id: its name up to the first dot):
//       DIR/turns/<id>.rttm   the speaker engine on the whole file (no transcription),
//       DIR/final/<id>.rttm   the speakers of the transcript's words after an import,
//       with --live also
//       DIR/live/<id>.rttm    the labels shown while "recording" it at --speed × real time,
//       DIR/live-final/<id>.rttm  the same recording's words after Stop.
//       DIR/summary.json: durations and timings.
//   apple-eval correct --dir DIR --tasks T.json --out O.json [--models DIR]
//       Fixes (M5): for each task {name, edit}, searches the transcript `concat --keep DIR` left
//       for the other places the fix may apply to. Output: per task its proposals and seconds.
//       eval/correct.py makes the tasks and scores the output.
//   apple-eval suggest --dir DIR --out O.json [--vocabulary FILE] [--limit-words N] [--models DIR]
//       Suggestions (M6): the language model and the name check on the transcript `concat --keep
//       DIR` left, each proposal checked against the audio. Output: every proposal with its
//       verdict and gain (kind model, spelling or word_list), the suggestions kept, and timings.
//       eval/suggest.py scores it. Needs Apple Intelligence with the --language.
//   apple-eval terms FILE... [--model | --model-only] [--language nl|en] [--out LIST.txt]
//                  [--json SUMMARY.json] [--text DIR] [--models DIR]
//       Words from documents (ADR 0010): each file read as the app reads a document
//       (DocumentText), then the core's rules (Glossary.rules), with --model also the on-device
//       model (Glossary.find; exits if it does not run here for the --language). The files'
//       words are merged and ranked as the app does (Glossary.merge, at most 300); with
//       --model-only, only the words the model found beyond the rules. --out writes
//       them as a word list (a `# <file>` comment per file, then one term per line); --json per
//       file the words per reason, how many the model added, its verdicts, and the seconds for
//       reading, rules and model. --text DIR (evaluation only; the app never stores a
//       document's text) writes each document's text as DIR/<file name>.txt, for
//       `eval/vocab.py coverage`. The token pieces come from the speech model in --models.
// --keep DIR (concat): also writes DIR/transcript.json, DIR/audio-16k.f32 and
//     DIR/utterances.json (each utterance's start and end in the joined audio, and its reference).
// --vocabulary FILE (concat, fleurs, live, resume, suggest): a word list, one term per line,
//     alternatives after `|`. The concat, fleurs and live summaries then report
//     `candidates_capped`: scoring jobs that reached the most candidates an utterance gets
//     (`wordListMaxCandidates()`), where a long list may have lost some.
//     resume: the list is given to the reopened recording (`LiveRecording.open(vocabulary:)`),
//     as the app does when a change was lost in a crash, and then looked for as `live
//     --vocabulary-at` does; only a list with words the recording's `applied` lacks. The summary's
//     `journal_list_terms` is how many words the journal already had (a list given before the
//     crash); `vocabulary_at_s` is when this run gave the list.
// --vocabulary-at S (live, resume; with --vocabulary): the recording starts with no list, and
//     the list is given once S seconds of audio are recorded (`LiveRecording.setVocabulary`),
//     as a person adding words during a meeting. After Stop, the words are looked for in what
//     came before (`WordListSearches`, as the app does). The summary adds `vocabulary_at_s`,
//     `midway_terms` (each word's first segment), `word_list_suggestions` (old, new, start,
//     source), and ref/hyp split at the first segment that had the list: `ref_before`,
//     `hyp_before`, `ref_after`, `hyp_after` (`vocab.py hits --part before|after`).
// --vocabulary-boost B (concat, fleurs, live, correct): how much worse a term may score and still be
//     written (default 4).
// --language nl|en (concat, fleurs, live, resume, correct, suggest, terms): the language spoken
//     (default nl): the core's sound key, instructions and thresholds, the searches' language,
//     and a `live` recording's language. resume uses the recording's own language (a different
//     --language is refused).
// --models: the app's support folder (default ~/Library/Application Support/Note Taker).
import AVFoundation
import Foundation
import SttKit

func arg(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// `--language nl|en`; Dutch when not given.
func spokenLanguage() -> SpokenLanguage {
    switch arg("--language") {
    case nil, "nl": return .nl
    case "en": return .en
    case let other?:
        log("--language: nl or en, not \(other)")
        exit(2)
    }
}

/// For messages: "Dutch" or "English".
func name(of language: SpokenLanguage) -> String {
    switch language {
    case .nl: "Dutch"
    case .en: "English"
    }
}

/// A word list from `--vocabulary FILE`; empty without one.
func vocabulary() throws -> [WordListTerm] {
    try arg("--vocabulary").map { WordList.parse(text: try String(contentsOfFile: $0, encoding: .utf8)) } ?? []
}

/// A word list given while recording (`--vocabulary-at`), or when a recording is reopened
/// (`resume --vocabulary`, `at` nil).
struct VocabularyChange: Sendable {
    let at: Double?
    let terms: [WordListTerm]
}

/// Counts the scoring jobs that reached the most candidates an utterance gets, as
/// `SessionHost.Stats.scoringCapped` does, for `concat`: an import reports no stats.
final class CappedScoring: AsrEngine, @unchecked Sendable {
    private let base: any AsrEngine
    private let lock = NSLock()
    private var count = 0

    init(_ base: any AsrEngine) { self.base = base }

    var capped: Int { lock.withLock { count } }
    var tokenPieces: [String] { base.tokenPieces }

    func transcribe(_ samples: [Float]) async throws -> AsrResult { try await base.transcribe(samples) }

    func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] {
        if job.candidates.count >= Int(wordListMaxCandidates()) { lock.withLock { count += 1 } }
        return try await base.score(job, audio: audio)
    }
}

func json(_ obj: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

struct Row { let file: String; let ref: String }

/// FLEURS TSV: id, file, raw transcription, normalized transcription, ...
func readTsv(_ path: String, limit: Int) throws -> [Row] {
    let rows = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").compactMap { line -> Row? in
        let c = line.split(separator: "\t", omittingEmptySubsequences: false)
        return c.count >= 3 ? Row(file: String(c[1]), ref: String(c[2])) : nil
    }
    return Array(rows.prefix(limit))
}

func text(_ t: Transcript) -> String {
    t.segments.flatMap(\.sentences).map(\.text).joined(separator: " ")
}

func decode16k(_ url: URL, scratch: URL) async throws -> [Float] {
    let raw = scratch.appendingPathComponent(UUID().uuidString + ".f32")
    defer { try? FileManager.default.removeItem(at: raw) }
    try await AudioDecoder.decode(url, to: raw)
    return try RawAudioFile(url: raw).read(0..<Int.max)
}

func writeWav(_ samples: [Float], to url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let block = 16_000 * 60
    for start in stride(from: 0, to: samples.count, by: block) {
        let chunk = samples[start..<min(start + block, samples.count)]
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.count))!
        buffer.frameLength = AVAudioFrameCount(chunk.count)
        chunk.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: chunk.count) }
        try file.write(from: buffer)
    }
}

/// All utterances, each followed by `gap` seconds of silence.
func concatenate(_ rows: [Row], dir: String, gap: Double, scratch: URL) async throws -> [Float] {
    try await concatenateWithBounds(rows, dir: dir, gap: gap, scratch: scratch).audio
}

/// ``concatenate(_:dir:gap:scratch:)``, with each utterance's start and end in seconds.
func concatenateWithBounds(
    _ rows: [Row], dir: String, gap: Double, scratch: URL
) async throws -> (audio: [Float], bounds: [(Double, Double)]) {
    var audio: [Float] = []
    var bounds: [(Double, Double)] = []
    for row in rows {
        let start = Double(audio.count) / 16_000
        audio += try await decode16k(URL(fileURLWithPath: dir).appendingPathComponent(row.file), scratch: scratch)
        bounds.append((start, Double(audio.count) / 16_000))
        audio += [Float](repeating: 0, count: Int(gap * 16_000))
    }
    log(String(format: "concatenated %d utterances: %.1f min", rows.count, Double(audio.count) / 16_000 / 60))
    return (audio, bounds)
}

/// Resident memory of this process, in MB.
/// RTTM lines for the transcript's words: one turn per run of words by one speaker, joined
/// across pauses shorter than half a second.
func rttm(_ segments: [Segment], id: String) -> String {
    var turns: [(start: Double, end: Double, speaker: UInt32)] = []
    for sentence in segments.sorted(by: { $0.start < $1.start }).flatMap(\.sentences) {
        guard let speaker = sentence.speaker else { continue }
        for w in sentence.words {
            if let last = turns.last, last.speaker == speaker, w.start - last.end < 0.5 {
                turns[turns.count - 1].end = max(last.end, w.end)
            } else {
                turns.append((w.start, w.end, speaker))
            }
        }
    }
    return rttm(turns, id: id)
}

func rttm(_ turns: [(start: Double, end: Double, speaker: UInt32)], id: String) -> String {
    turns.map {
        String(format: "SPEAKER %@ 1 %.3f %.3f <NA> <NA> S%u <NA> <NA>\n", id, $0.start, $0.end - $0.start, $0.speaker)
    }.joined()
}

/// The `diarize` mode (see the top of this file).
func diarize(files: [URL], out: URL, live: Bool, speed: Double, engines: Engines, scratch: URL) async throws {
    guard let speakers = engines.speakers else { log("no speaker engine"); exit(1) }
    for sub in ["turns", "final"] + (live ? ["live", "live-final"] : []) {
        try FileManager.default.createDirectory(at: out.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    func write(_ text: String, _ sub: String, _ id: String) throws {
        try text.write(to: out.appendingPathComponent(sub).appendingPathComponent("\(id).rttm"), atomically: true, encoding: .utf8)
    }
    var summary: [[String: Any]] = []
    for file in files {
        let id = String(file.lastPathComponent.split(separator: ".").first ?? "")
        let samples = try await decode16k(file, scratch: scratch)
        let audio = InMemoryAudio(samples)
        let secs = Double(samples.count) / 16_000
        var row: [String: Any] = ["id": id, "audio_s": secs]

        if CommandLine.arguments.contains("--live-only") {
            row["audio_s"] = secs
        }
        var clock = Date()
        let turns = CommandLine.arguments.contains("--live-only")
            ? [] : try await speakers.diarize(audio, upTo: samples.count) { _ in }
        let diarizeS = Date().timeIntervalSince(clock)
        try write(rttm(turns.map { ($0.start, $0.end, $0.speaker) }, id: id), "turns", id)
        row["diarize_s"] = diarizeS
        row["engine_speakers"] = Set(turns.map(\.speaker)).count
        log(String(format: "%@: %.1f min, speakers %.1fs (%.0f× real time), %d speakers",
                   id, secs / 60, diarizeS, secs / diarizeS, Set(turns.map(\.speaker)).count))

        clock = Date()
        var transcript: Transcript?
        var stats: SessionHost.Stats?
        let skipImport = CommandLine.arguments.contains("--live-only")
        for try await event in FileTranscription.transcribe(
            skipImport ? InMemoryAudio([]) : audio, asr: engines.asr, vad: engines.vad, speakers: speakers) {
            if case .finished(let t, let s) = event { transcript = t; stats = s }
        }
        let importS = Date().timeIntervalSince(clock)
        guard let transcript else { exit(1) }
        try write(rttm(transcript.segments, id: id), "final", id)
        row["import_s"] = importS
        row["import_speakers"] = transcript.speakers.count
        row["import_asr_s"] = stats?.engineSeconds ?? 0
        log(String(format: "%@: import with speakers %.1fs (%.0f× real time), %d speakers",
                   id, importS, secs / importS, transcript.speakers.count))

        if live {
            let store = RecordingStore(baseDirectory: scratch.appendingPathComponent(id))
            let recording = try await store.addRecording(title: id)
            var config = liveConfig()
            if let t = arg("--speaker-threshold").flatMap(Float.init) { config.speakerThreshold = t }
            if let w = arg("--speaker-window").flatMap(UInt32.init) { config.speakerWindowMs = w }
            if let m = arg("--speaker-min-new").flatMap(UInt32.init) { config.speakerMinNewMs = m }
            let session = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: .record, config: config)
            let capture = FakeAudioCapture(samples: samples, speed: speed)
            let stream = try capture.start()
            // One reader of the events: it keeps the final segments and stops the capture at the end.
            let collector = Task { () -> [UInt64: Segment] in
                var finals: [UInt64: Segment] = [:]
                for await event in session.events {
                    switch event {
                    case .transcript(.finalized(let s)): finals[s.id] = s
                    case .status(let s) where s.duration >= secs - 0.01: capture.stop()
                    default: break
                    }
                }
                return finals
            }
            try await session.record(from: stream)
            let stopped = Date()
            let done = try await session.finish()
            let afterStop = Date().timeIntervalSince(stopped)
            let finals = await collector.value
            try write(rttm(Array(finals.values), id: id), "live", id)
            guard let saved = try await store.transcript(for: done.id) else { exit(1) }
            try write(rttm(saved.segments, id: id), "live-final", id)
            let liveStats = await session.stats()
            row["live_speakers"] = Set(finals.values.flatMap(\.sentences).compactMap(\.speaker)).count
            row["live_final_speakers"] = saved.speakers.count
            row["finish_after_stop_s"] = afterStop
            row["embed_jobs"] = liveStats.embedJobs
            row["embed_s"] = liveStats.embedSeconds
            row["max_backlog_s"] = await session.maxBacklog
            log(String(format: "%@: live %d speakers, after Stop %d; %d embeddings in %.1fs; finished %.1fs after Stop",
                       id, row["live_speakers"] as! Int, saved.speakers.count, liveStats.embedJobs,
                       liveStats.embedSeconds, afterStop))
        }
        summary.append(row)
        try json(summary).write(to: out.appendingPathComponent("summary.json"), atomically: true, encoding: .utf8)
    }
}

func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
}

/// The process's physical footprint and its peak so far (MB): what Activity Monitor shows as
/// Memory and what macOS weighs under memory pressure (SttKit's ``ProcessMemory``, which the app's
/// measuring mode uses too).
func footprintMB() -> (now: Double, peak: Double) { ProcessMemory.footprintMB() }

/// CPU time used by this process so far (user + system, seconds).
func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let t = { (v: timeval) in Double(v.tv_sec) + Double(v.tv_usec) / 1e6 }
    return t(usage.ru_utime) + t(usage.ru_stime)
}

/// Memory in use on the whole Mac (MB): active, wired and compressed pages. For processes the
/// app relies on but does not own, such as the on-device language model.
func systemUsedMB() -> Double {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return 0 }
    let pages = Double(stats.active_count) + Double(stats.wire_count) + Double(stats.compressor_page_count)
    return pages * Double(sysconf(_SC_PAGESIZE)) / 1_048_576
}

/// A meeting heard through the Mac's speakers: `audio` as the Mac plays it, mixed with the
/// microphone hearing it again `delayMs` later and `db` quieter, the way ``MeetingCapture`` mixes
/// them (100 ms chunks).
func withEcho(_ audio: [Float], delayMs: Double, db: Double) -> [Float] {
    let delay = Int(delayMs * 16), gain = Float(pow(10, db / 20))
    var mixer = AudioMixer()
    var out: [Float] = []
    out.reserveCapacity(audio.count)
    for start in stride(from: 0, to: audio.count, by: 1_600) {
        let end = min(start + 1_600, audio.count)
        mixer.addSystem(Array(audio[start..<end]))
        let heard = (start..<end).map { $0 >= delay ? audio[$0 - delay] * gain : 0 }
        out += mixer.mix(heard)
    }
    return out
}

struct Report: Sendable {
    let recorded, backlog, wall, rss, footprint, cpu: Double
    var json: [String: Any] {
        ["recorded_s": recorded, "backlog_s": backlog, "wall_s": wall, "rss_mb": rss, "footprint_mb": footprint,
         "cpu_s": cpu]
    }
}

/// "Records" `samples` into `live` at `speed`, reporting as it goes, then finishes the recording.
/// With a `change`, the word list is given at its time (or was given when `live` was opened),
/// and after Stop its words are looked for in what came before, as the app does. `bounds` are
/// the utterances' start and end in the whole audio (`concatenateWithBounds`).
func record(
    _ samples: ArraySlice<Float>, into live: LiveRecording, store: RecordingStore, speed: Double, killAfter: Double?,
    reportEvery: Double, rows: [Row], bounds: [(Double, Double)] = [], extra: [String: Any], out: String,
    engines: Engines, suggest: Bool = false, change: VocabularyChange? = nil, boost: Float? = nil
) async throws {
    let capture = FakeAudioCapture(samples: Array(samples), speed: speed)
    let stream = try capture.start()
    let opened = await live.status.duration
    let target = opened + Double(samples.count) / 16_000
    let start = Date()
    let monitor = Task { () -> (reports: [Report], changedAt: Double?) in
        var reports: [Report] = []
        var next = reportEvery
        // A list given when the recording was opened counts from there.
        var changedAt: Double? = change != nil && change?.at == nil ? opened : nil
        for await event in live.events {
            guard case .status(let s) = event else { continue }
            if let killAfter, s.duration >= killAfter {
                log(String(format: "killing myself at %.1f s recorded", s.duration))
                kill(getpid(), SIGKILL)
            }
            if let change, let at = change.at, changedAt == nil, s.duration >= at {
                changedAt = s.duration
                await live.setVocabulary(change.terms)
                log(String(format: "word list of %d terms given at %.1f s recorded", change.terms.count, s.duration))
            }
            if s.duration >= next {
                next += reportEvery
                let rss = residentMB(), footprint = footprintMB().now, cpu = cpuSeconds()
                reports.append(Report(
                    recorded: s.duration, backlog: s.backlog, wall: Date().timeIntervalSince(start), rss: rss,
                    footprint: footprint, cpu: cpu))
                log(String(format: "%6.1f min recorded, backlog %.2f s, %.0f MB (footprint %.0f MB), CPU %.0f s",
                           s.duration / 60, s.backlog, rss, footprint, cpu))
            }
            if s.duration >= target - 0.01 { capture.stop() }
        }
        return (reports, changedAt)
    }
    var diskFull = false
    do {
        try await live.record(from: stream)
    } catch RecordingError.diskFull {
        // As the app does: stop, then finish what was recorded.
        log(String(format: "disk full: recording stopped at %.1f s", await live.status.duration))
        capture.stop()
        diskFull = true
    }
    let stopped = Date()
    let cpuAtStop = cpuSeconds()
    let done = try await live.finish()
    let finishCpu = cpuSeconds() - cpuAtStop
    let finishWall = Date().timeIntervalSince(stopped)
    let (reports, changedAt) = await monitor.value
    let stats = await live.stats()
    let maxBacklog = await live.maxBacklog
    guard let transcript = try await store.transcript(for: done.id) else { exit(1) }
    var summary: [String: Any] = [
        "audio_s": done.duration, "wall_s": Date().timeIntervalSince(start), "speed": speed,
        "finish_after_stop_s": Date().timeIntervalSince(stopped),
        "max_backlog_s": maxBacklog, "reports": reports.map(\.json),
        "jobs": stats.jobs, "live_jobs": stats.liveJobs, "skipped_live_jobs": stats.skippedLiveJobs,
        "engine_s": stats.engineSeconds, "vad_s": stats.vadSeconds,
        "cpu_s": cpuSeconds(), "finish_cpu_s": finishCpu, "finish_wall_s": finishWall, "disk_full": diskFull,
        "peak_footprint_mb": footprintMB().peak, "peak_rss_mb": reports.map(\.rss).max() ?? 0,
        "final_segments": transcript.segments.count, "words": done.wordCount,
        "ref": rows.map(\.ref).joined(separator: " "), "hyp": text(transcript),
        "language": done.spokenLanguage.code, "candidates_capped": stats.scoringCapped,
    ]
    if let change {
        summary.merge(try await lookForChangedWords(
            change, changedAt: changedAt, recording: done, transcript: transcript, store: store, asr: engines.asr,
            boost: boost, rows: rows, bounds: bounds)) { _, new in new }
    }
    if suggest {
        // The pass the app runs after Stop, with the on-device language model (its own process:
        // measured as the Mac's memory in use, sampled while it runs).
        let before = systemUsedMB()
        let sampling = Task { () -> Double in
            var peak = before
            while !Task.isCancelled {
                peak = max(peak, systemUsedMB())
                try? await Task.sleep(for: .milliseconds(500))
            }
            return peak
        }
        let audio = try RawAudioFile(url: store.analysisURL(for: done.id))
        let t0 = Date(), c0 = cpuSeconds()
        let found = try await Suggestions.find(
            transcript, terms: [], audio: audio, asr: engines.asr, model: FoundationLanguageModel(),
            language: done.spokenLanguage)
        sampling.cancel()
        let peak = await sampling.value
        summary["suggest"] = [
            "wall_s": Date().timeIntervalSince(t0), "cpu_s": cpuSeconds() - c0,
            "model_s": found.modelSeconds, "scoring_s": found.scoringSeconds,
            "kept": Suggestions.list(found.transcript).count,
            "system_used_before_mb": before, "system_used_peak_mb": peak,
            "peak_footprint_mb": footprintMB().peak,
        ] as [String: Any]
        log(String(format: "suggestions: %.0f s, Mac memory in use %.0f → %.0f MB", Date().timeIntervalSince(t0), before, peak))
    }
    summary["peak_footprint_mb"] = footprintMB().peak
    summary.merge(extra) { a, _ in a }
    try json(summary).write(toFile: out, atomically: true, encoding: .utf8)
    log(String(format: "recorded %.1f min, largest backlog %.2f s, %d live passes (%d skipped), finished %.1f s after stop",
               done.duration / 60, maxBacklog, stats.liveJobs, stats.skippedLiveJobs, Date().timeIntervalSince(stopped)))
}

/// After a recording whose word list was given midway: its words looked for in what came before
/// (as the app does after Stop), and the reference and transcript split where the list was first
/// used, so `vocab.py hits --part before|after` can score each part.
func lookForChangedWords(
    _ change: VocabularyChange, changedAt: Double?, recording: Recording, transcript: Transcript,
    store: RecordingStore, asr: any AsrEngine, boost: Float?, rows: [Row], bounds: [(Double, Double)]
) async throws -> [String: Any] {
    let midway = recording.midway ?? []
    let terms = WordListSearches.terms(
        merged: change.terms, applied: recording.applied ?? [], midway: midway, source: { _ in .recording })
    let clock = Date()
    let found = try await WordListSearches.find(
        transcript, terms: terms, language: recording.spokenLanguage,
        audio: try RawAudioFile(url: store.analysisURL(for: recording.id)), asr: asr,
        boost: boost ?? defaultConfig().vocabularyBoost)
    let searchS = Date().timeIntervalSince(clock)
    var out: [String: Any] = [
        "word_list_terms": change.terms.count, "word_list_search_s": searchS, "word_list_found": found.found,
        "midway_terms": midway.map {
            ["text": $0.text, "alternatives": $0.alternatives, "from_segment": Int($0.fromSegment)] as [String: Any]
        },
        "word_list_suggestions": Suggestions.list(found.transcript).filter { $0.kind == .wordList }.map {
            ["old": $0.oldText, "new": $0.newText, "start": $0.start, "source": $0.source ?? ""] as [String: Any]
        },
    ]
    if let changedAt { out["vocabulary_at_s"] = changedAt }
    log(String(format: "%d midway words; the word-list search made %d suggestions in %.1f s",
               midway.count, found.found, searchS))

    // The first segment that had the list: the midway words' (all given at once). Without one,
    // the list came before the first segment (all after), or never (all before).
    let segments = transcript.segments.sorted { $0.start < $1.start }
    let first: UInt64? = midway.map(\.fromSegment).min() ?? (changedAt == nil ? nil : 0)
    let after = first.map { f in segments.filter { $0.id >= f } } ?? []
    let before = first.map { f in segments.filter { $0.id < f } } ?? segments
    let split = after.first?.start ?? .infinity
    let isBefore = zip(rows, bounds).map { $1.0 + ($1.1 - $1.0) / 2 < split }
    func words(_ segs: [Segment]) -> String { segs.flatMap(\.sentences).map(\.text).joined(separator: " ") }
    func refs(_ keep: Bool) -> String {
        zip(rows, isBefore).filter { $0.1 == keep }.map(\.0.ref).joined(separator: " ")
    }
    if split.isFinite { out["split_s"] = split }
    out["ref_before"] = refs(true)
    out["hyp_before"] = words(before)
    out["ref_after"] = refs(false)
    out["hyp_after"] = words(after)
    return out
}

@main
struct AppleEval {
    static func main() async throws {
        let mode = CommandLine.arguments.dropFirst().first ?? ""
        let language = spokenLanguage()
        if mode == "correct" {
            guard let dir = arg("--dir"), let tasks = arg("--tasks"), let out = arg("--out") else {
                log("usage: apple-eval correct --dir DIR --tasks T.json --out O.json [--language nl|en] [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let engines = try await SpeechModels(baseDirectory: base).load { _ in }
            try await correct(
                dir: URL(fileURLWithPath: dir), tasks: URL(fileURLWithPath: tasks), out: out, asr: engines.asr,
                boost: arg("--vocabulary-boost").flatMap(Float.init) ?? correctionBoost(), language: language)
            return
        }
        if mode == "suggest" {
            guard let dir = arg("--dir"), let out = arg("--out") else {
                log("usage: apple-eval suggest --dir DIR --out O.json [--vocabulary FILE] [--limit-words N] [--language nl|en] [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let engines = try await SpeechModels(baseDirectory: base).load { _ in }
            try await suggest(
                dir: URL(fileURLWithPath: dir), out: out, terms: try vocabulary().map(\.term), asr: engines.asr,
                limitWords: arg("--limit-words").flatMap(Int.init), language: language)
            return
        }
        if mode == "terms" {
            // The files: every argument after the mode that is not a flag or a flag's value.
            let valued: Set<String> = ["--language", "--out", "--json", "--text", "--models"]
            var files: [URL] = []
            var rest = CommandLine.arguments.dropFirst(2)
            while let a = rest.popFirst() {
                if valued.contains(a) {
                    _ = rest.popFirst()
                } else if a == "--model" || a == "--model-only" {
                    continue
                } else if a.hasPrefix("--") {
                    log("terms: unknown option \(a)")
                    exit(2)
                } else {
                    files.append(URL(fileURLWithPath: a))
                }
            }
            guard !files.isEmpty else {
                log("usage: apple-eval terms FILE... [--model | --model-only] [--language nl|en] [--out LIST.txt] [--json SUMMARY.json] [--text DIR] [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let engines = try await SpeechModels(baseDirectory: base).load { _ in }
            let modelOnly = CommandLine.arguments.contains("--model-only")
            try await terms(
                files: files, language: language, useModel: modelOnly || CommandLine.arguments.contains("--model"),
                modelOnly: modelOnly,
                pieces: engines.asr.tokenPieces, out: arg("--out"), summary: arg("--json"),
                textDir: arg("--text").map { URL(fileURLWithPath: $0) })
            return
        }
        if mode == "join" {
            // Only the joined audio, as concat makes it, without transcribing (eval/ios/measure.sh).
            guard let tsv = arg("--tsv"), let dir = arg("--audio-dir"), let out = arg("--out"), let refOut = arg("--ref") else {
                log("usage: apple-eval join --tsv T --audio-dir D --out O.wav --ref R.json [--gap 1.0] [--limit N]")
                exit(2)
            }
            let rows = try readTsv(tsv, limit: Int(arg("--limit") ?? "") ?? .max)
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("apple-eval-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let (audio, bounds) = try await concatenateWithBounds(
                rows, dir: dir, gap: Double(arg("--gap") ?? "1.0") ?? 1.0, scratch: scratch)
            try writeWav(audio, to: URL(fileURLWithPath: out))
            let reference: [String: Any] = [
                "audio_s": Double(audio.count) / 16_000, "utterances": rows.count,
                "ref": rows.map(\.ref).joined(separator: " "),
                "bounds": zip(rows, bounds).map { row, b in ["start": b.0, "end": b.1, "file": row.file] as [String: Any] },
            ]
            try json(reference).write(toFile: refOut, atomically: true, encoding: .utf8)
            log(String(format: "wrote %@ (%.1f min) and %@", out, Double(audio.count) / 16_000 / 60, refOut))
            return
        }
        if mode == "cloud" {
            if let zones = arg("--remove"), !zones.isEmpty {
                let cloud = CloudTransport(zonePrefix: zones)
                _ = try await cloud.account()
                try await cloud.removeTestZones()
                log("removed the zones \(zones)…: all as sync expects")
                return
            }
            // Zones of its own, removed again whatever happens.
            let cloud = CloudTransport(zonePrefix: "Check-\(UUID().uuidString.prefix(8))-")
            let began = Date()
            var failed: (any Error)?
            do {
                try await SyncTransportCheck(cloud, deleteEverything: { try await cloud.removeTestZones() }) {
                    log(String(format: "%6.1f s  %@", Date().timeIntervalSince(began), $0))
                }.run()
            } catch { failed = error }
            do { try await cloud.removeTestZones() } catch { failed = failed ?? error }
            if let failed {
                log("FAILED: \(failed)")
                exit(1)
            }
            log(String(format: "%6.1f s  all as sync expects", Date().timeIntervalSince(began)))
            return
        }
        if mode == "macsound" {
            let seconds = Double(arg("--seconds") ?? "5") ?? 5
            let capture = SystemAudioCapture()
            var samples: [Float] = []
            let stop = Task {
                try? await Task.sleep(for: .seconds(seconds))
                capture.stop()
            }
            for try await chunk in try capture.start() { samples += chunk }
            stop.cancel()
            let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(max(samples.count, 1))).squareRoot()
            let nonzero = samples.filter { $0 != 0 }.count
            log(String(format: "%.2f s of Mac sound, RMS %.1f dBFS, %d of %d samples not silent",
                       Double(samples.count) / 16_000, 20 * log10(max(rms, 1e-9)), nonzero, samples.count))
            if let out = arg("--out") {
                try samples.withUnsafeBufferPointer { Data(buffer: $0) }.write(to: URL(fileURLWithPath: out))
            }
            return
        }
        if mode == "diarize" {
            guard let audio = arg("--audio"), let out = arg("--out") else {
                log("usage: apple-eval diarize --audio A[,B...] --out DIR [--live] [--speed 10] [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("apple-eval-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let engines = try await SpeechModels(baseDirectory: base).load { p in
                if p.fraction < 1 { log(String(format: "models %.0f%%", p.fraction * 100)) }
            }
            try await diarize(
                files: audio.split(separator: ",").map { URL(fileURLWithPath: String($0)) },
                out: URL(fileURLWithPath: out), live: CommandLine.arguments.contains("--live"),
                speed: Double(arg("--speed") ?? "10") ?? 10, engines: engines, scratch: scratch)
            return
        }
        guard ["concat", "fleurs", "live", "resume"].contains(mode), let tsv = arg("--tsv"), let dir = arg("--audio-dir"),
              let out = arg("--out"), mode != "resume" || arg("--store") != nil
        else {
            log("usage: apple-eval concat|fleurs|live|resume --tsv T --audio-dir D --out O [--gap S] [--limit N] [--language nl|en] [--models DIR]")
            log("       [--vocabulary FILE] [--vocabulary-boost B]; live: [--speed X] [--store DIR] [--kill-after S] [--report-every S]")
            log("       [--vocabulary-at S]; resume: --store DIR [--finish] [--vocabulary FILE [--vocabulary-at S]]")
            exit(2)
        }
        let vocabularyAt = arg("--vocabulary-at").flatMap(Double.init)
        if arg("--vocabulary-at") != nil && (vocabularyAt == nil || arg("--vocabulary") == nil || !["live", "resume"].contains(mode)) {
            log("--vocabulary-at S: seconds, with --vocabulary, for live and resume")
            exit(2)
        }
        let rows = try readTsv(tsv, limit: Int(arg("--limit") ?? "") ?? .max)
        let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("apple-eval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let loadStart = Date()
        let engines = try await SpeechModels(baseDirectory: base).load { p in
            if p.fraction < 1 { log(String(format: "models %.0f%%", p.fraction * 100)) }
        }
        log(String(format: "models loaded in %.1fs", Date().timeIntervalSince(loadStart)))
        let store = RecordingStore(baseDirectory: arg("--store").map { URL(fileURLWithPath: $0) } ?? scratch)
        let gap = Double(arg("--gap") ?? "1.0") ?? 1.0
        let speed = Double(arg("--speed") ?? "1") ?? 1
        let reportEvery = Double(arg("--report-every") ?? "60") ?? 60
        let wordList = try vocabulary()
        if !wordList.isEmpty { log("word list: \(wordList.count) terms") }
        let boost = arg("--vocabulary-boost").flatMap(Float.init)
        // With --vocabulary-at the recording starts with no list.
        let startList = vocabularyAt == nil ? wordList : []
        /// `config` with the start list, the language and --vocabulary-boost; nil without a
        /// boost (then the recording's own settings, which have its list and language).
        func tuned(_ config: CoreConfig) -> CoreConfig? {
            guard let boost else { return nil }
            var config = config.with(wordList: startList, language: language)
            config.vocabularyBoost = boost
            return config
        }

        if mode == "live" {
            var (audio, bounds) = try await concatenateWithBounds(rows, dir: dir, gap: gap, scratch: scratch)
            var extra: [String: Any] = [:]
            if let echo = arg("--echo") {
                let parts = echo.split(separator: ",").compactMap { Double($0) }
                let ms = parts.first ?? 40, db = parts.count > 1 ? parts[1] : -12
                audio = withEcho(audio, delayMs: ms, db: db)
                extra = ["echo_ms": ms, "echo_db": db]
                log(String(format: "echo: %.0f ms later, %.0f dB", ms, db))
            }
            let recording = try await store.addRecording(
                title: "apple-eval live", context: nil, language: language, words: [], applied: startList)
            let live = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: .record, config: tuned(liveConfig()),
                space: CommandLine.arguments.contains("--no-space-check") ? DiskSpace { _ in nil } : .system)
            try await record(
                audio[...], into: live, store: store, speed: speed, killAfter: arg("--kill-after").flatMap(Double.init),
                reportEvery: reportEvery, rows: rows, bounds: bounds, extra: extra, out: out, engines: engines,
                suggest: CommandLine.arguments.contains("--suggest"),
                change: vocabularyAt.map { VocabularyChange(at: $0, terms: wordList) }, boost: boost)
        } else if mode == "resume" {
            let (audio, bounds) = try await concatenateWithBounds(rows, dir: dir, gap: gap, scratch: scratch)
            guard let recording = await store.all().first(where: { $0.state == .recording }) else {
                log("no interrupted recording in --store")
                exit(1)
            }
            if arg("--language") != nil && language != recording.spokenLanguage {
                log("the recording is in \(name(of: recording.spokenLanguage)), not \(name(of: language))")
                exit(2)
            }
            // --vocabulary: given at open (a change a crash lost), or at --vocabulary-at; only a
            // list with words the recording lacks is a change.
            let isChange = !WordListTerm.added(from: recording.applied ?? [], to: wordList).isEmpty
            let change = isChange ? VocabularyChange(at: vocabularyAt, terms: wordList) : nil
            if !wordList.isEmpty && !isChange {
                log("--vocabulary: the recording already has these words; nothing is given or looked for")
            }
            let journal = (try? String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8)) ?? ""
            let state = readJournal(text: journal)
            let recorded = try AppendableAudioFile(url: store.analysisURL(for: recording.id)).sampleCount
            // A list given before the crash (`live --vocabulary-at`) is in the journal: then
            // `vocabulary_at_s` is only when this run gave it again.
            let extra: [String: Any] = [
                "interrupted_at_s": Double(recorded) / 16_000,
                "resumed_from_s": Double(state.checkpoint?.resumeSample ?? 0) / 16_000,
                "kept_segments": state.segments.count,
                "journal_list_terms": (state.checkpoint?.vocabulary ?? []).filter { $0.untilSegment == nil }.count,
            ]
            log(String(format: "interrupted at %.1f s; journal resumes from %.1f s with %d final segments",
                       Double(recorded) / 16_000, Double(state.checkpoint?.resumeSample ?? 0) / 16_000, state.segments.count))
            let finishing = arg("--finish") != nil || CommandLine.arguments.contains("--finish")
            let live = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: finishing ? .finish : .record,
                vocabulary: change != nil && vocabularyAt == nil ? wordList : nil)
            try await record(
                audio[min(recorded, audio.count)...].prefix(finishing ? 0 : .max), into: live, store: store, speed: speed,
                killAfter: nil, reportEvery: reportEvery, rows: rows, bounds: bounds, extra: extra, out: out,
                engines: engines, suggest: CommandLine.arguments.contains("--suggest"), change: change, boost: boost)
        } else if mode == "concat" {
            var (audio, bounds) = try await concatenateWithBounds(rows, dir: dir, gap: gap, scratch: scratch)
            let wav = scratch.appendingPathComponent("concat.wav")
            try writeWav(audio, to: wav)
            let secs = Double(audio.count) / 16_000
            audio = []

            let recording = try await store.add(
                copying: wav, context: nil, language: language, words: [], applied: wordList)
            // The import reports no stats: count the capped scoring jobs on the way.
            let scoring = CappedScoring(engines.asr)
            let start = Date()
            var finished: Recording?
            var lastLogged = 0.0
            for try await event in RecordingImport.run(
                recording, store: store, engines: Engines(asr: scoring, vad: engines.vad, speakers: engines.speakers),
                config: tuned(importConfig())) {
                switch event {
                case .progress(let p) where p - lastLogged >= 0.1:
                    lastLogged = p
                    log(String(format: "%.0f%%", p * 100))
                case .finished(let r): finished = r
                default: break
                }
            }
            let wall = Date().timeIntervalSince(start)
            guard let finished, let transcript = try await store.transcript(for: finished.id) else { exit(1) }
            let maxSeg = transcript.segments.map { $0.end - $0.start }.max() ?? 0
            let summary: [String: Any] = [
                "audio_s": secs, "wall_s": wall, "rtfx": secs / wall, "final_segments": transcript.segments.count,
                "max_segment_s": maxSeg, "words": finished.wordCount, "word_list_terms": wordList.count,
                "candidates_capped": scoring.capped, "language": language.code,
                "ref": rows.map(\.ref).joined(separator: " "), "hyp": text(transcript),
            ]
            try json(summary).write(toFile: out, atomically: true, encoding: .utf8)
            if let keep = arg("--keep").map({ URL(fileURLWithPath: $0) }) {
                let fm = FileManager.default
                try fm.createDirectory(at: keep, withIntermediateDirectories: true)
                try transcriptToJson(transcript: transcript).write(
                    to: keep.appendingPathComponent("transcript.json"), atomically: true, encoding: .utf8)
                let audioCopy = keep.appendingPathComponent("audio-16k.f32")
                try? fm.removeItem(at: audioCopy)
                try fm.copyItem(at: store.analysisURL(for: finished.id), to: audioCopy)
                try json(zip(rows, bounds).map { row, b in ["start": b.0, "end": b.1, "ref": row.ref] as [String: Any] })
                    .write(to: keep.appendingPathComponent("utterances.json"), atomically: true, encoding: .utf8)
            }
            log(String(format: "audio %.1f min, wall %.1fs (%.1f× real time), %d segments, longest %.1fs",
                       secs / 60, wall, secs / wall, transcript.segments.count, maxSeg))
        } else {
            var lines: [String] = []
            var audioTotal = 0.0, wallTotal = 0.0
            var capped = 0
            for (n, row) in rows.enumerated() {
                let samples = try await decode16k(URL(fileURLWithPath: dir).appendingPathComponent(row.file), scratch: scratch)
                let start = Date()
                var transcript: Transcript?
                var stats: SessionHost.Stats?
                for try await event in FileTranscription.transcribe(
                    InMemoryAudio(samples), asr: engines.asr, vad: engines.vad,
                    config: tuned(importConfig()) ?? importConfig().with(wordList: wordList, language: language)) {
                    if case .finished(let t, let s) = event { (transcript, stats) = (t, s) }
                }
                capped += stats?.scoringCapped ?? 0
                let wall = Date().timeIntervalSince(start)
                let secs = Double(samples.count) / 16_000
                audioTotal += secs
                wallTotal += wall
                lines.append(try json([
                    "id": row.file, "ref": row.ref, "hyp": transcript.map(text) ?? "",
                    "audio_s": secs, "wall_s": wall, "segments": transcript?.segments.count ?? 0,
                    "candidates_capped": stats?.scoringCapped ?? 0,
                ]))
                if (n + 1) % 50 == 0 { log("\(n + 1)/\(rows.count) utterances") }
            }
            try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
            log(String(format: "%d utterances, %.1f min audio, %.1fs (%.1f× real time), %d scoring jobs capped",
                       rows.count, audioTotal / 60, wallTotal, audioTotal / wallTotal, capped))
        }
    }
}

/// `apple-eval correct`: each task's fix searched in a kept transcript (see the header).
func correct(
    dir: URL, tasks: URL, out: String, asr: any AsrEngine, boost: Float, language: SpokenLanguage
) async throws {
    let transcript = try transcriptFromJson(
        json: String(contentsOf: dir.appendingPathComponent("transcript.json"), encoding: .utf8))
    let audio = try RawAudioFile(url: dir.appendingPathComponent("audio-16k.f32"))
    guard let list = try JSONSerialization.jsonObject(with: Data(contentsOf: tasks)) as? [[String: Any]] else {
        log("tasks: expected a JSON list")
        exit(2)
    }
    var results: [[String: Any]] = []
    var total = 0.0
    for (n, task) in list.enumerated() {
        guard let e = task["edit"] as? [String: Any], let first = e["first"] as? Int, let count = e["count"] as? Int,
              let text = e["text"] as? String, let wrong = e["wrong"] as? String, let right = e["right"] as? String
        else { continue }
        let edit = Edit(first: UInt32(first), count: UInt32(count), text: text, wrong: wrong, right: right)
        let start = Date()
        let search = try await Corrections.search(
            transcript, edit: edit, audio: audio, asr: asr, boost: boost, language: language)
        let secs = Date().timeIntervalSince(start)
        total += secs
        results.append([
            "name": task["name"] ?? "", "seconds": secs,
            "proposals": search.proposals.map { p in
                [
                    "first": Int(p.first), "count": Int(p.count), "old": p.oldText, "new": p.newText,
                    "same": p.same, "checked": p.checked, "start": p.start,
                ] as [String: Any]
            },
        ])
        if (n + 1) % 20 == 0 { log("\(n + 1)/\(list.count) fixes") }
    }
    try json(results).write(toFile: out, atomically: true, encoding: .utf8)
    log(String(format: "%d fixes in %.1f s (%.2f s each)", results.count, total, total / Double(max(results.count, 1))))
}

/// `apple-eval suggest`: suggestions for a kept transcript (see the header).
func suggest(
    dir: URL, out: String, terms: [Term], asr: any AsrEngine, limitWords: Int?, language: SpokenLanguage
) async throws {
    var transcript = try transcriptFromJson(
        json: String(contentsOf: dir.appendingPathComponent("transcript.json"), encoding: .utf8))
    if let limitWords {
        // The first segments, up to about that many words (a quicker run).
        var n = 0
        transcript.segments = Array(transcript.segments.prefix { seg in
            defer { n += seg.sentences.reduce(0) { $0 + $1.words.count } }
            return n < limitWords
        })
    }
    let audio = try RawAudioFile(url: dir.appendingPathComponent("audio-16k.f32"))
    let model = FoundationLanguageModel()
    guard model.isAvailable(for: language) else {
        log("Apple Intelligence is not available here, or does not support \(name(of: language))")
        exit(1)
    }
    let start = Date()
    let result = try await Suggestions.find(
        transcript, terms: terms, audio: audio, asr: asr, model: model, language: language)
    let wall = Date().timeIntervalSince(start)
    func kind(_ k: SuggestionKind) -> String {
        switch k {
        case .model: "model"
        case .spelling: "spelling"
        case .wordList: "word_list"
        }
    }
    let output: [String: Any] = [
        "audio_s": transcript.segments.last?.end ?? 0,
        "words": transcript.segments.reduce(0) { $0 + $1.sentences.reduce(0) { $0 + $1.words.count } },
        "wall_s": wall, "model_s": result.modelSeconds, "scoring_s": result.scoringSeconds,
        "min_gain": suggestionMinGainFor(language: language), "language": language.code,
        "verdicts": result.verdicts.map { v in
            var d: [String: Any] = [
                "kind": kind(v.kind), "old": v.oldText, "new": v.newText, "count": Int(v.count),
                "verdict": v.verdict,
            ]
            if let first = v.first { d["first"] = Int(first) }
            if let gain = v.gain { d["gain"] = Double(gain) }
            return d
        },
        "suggestions": Suggestions.list(result.transcript).map { s in
            [
                "kind": kind(s.kind), "first": Int(s.first), "count": Int(s.count), "old": s.oldText,
                "new": s.newText, "start": s.start,
            ] as [String: Any]
        },
    ]
    try json(output).write(toFile: out, atomically: true, encoding: .utf8)
    log(String(format: "%d proposals, %d kept, in %.1f s (model %.1f s, scoring %.1f s)",
               result.verdicts.count, Suggestions.list(result.transcript).count, wall, result.modelSeconds,
               result.scoringSeconds))
}

/// When the rules' words came, for `terms`' timings (`Glossary.find` calls back from its task).
final class RulesDone: @unchecked Sendable {
    private let lock = NSLock()
    private var done: (at: Date, count: Int)?

    func set(_ count: Int) { lock.withLock { done = (Date(), count) } }
    var value: (at: Date, count: Int)? { lock.withLock { done } }
}

/// As the core writes it (`TermReason`, snake case).
func label(_ reason: TermReason) -> String {
    switch reason {
    case .names: "names"
    case .name: "name"
    case .surnameAlone: "surname_alone"
    case .abbreviation: "abbreviation"
    case .shape: "shape"
    case .unknown: "unknown"
    case .model: "model"
    }
}

/// `apple-eval terms`: the words of documents, as the app finds them (see the header).
func terms(
    files: [URL], language: SpokenLanguage, useModel: Bool, modelOnly: Bool, pieces: [String], out: String?,
    summary: String?, textDir: URL?
) async throws {
    let model = FoundationLanguageModel()
    if useModel && !model.isAvailable(for: language) {
        log("Apple Intelligence is not available here, or does not support \(name(of: language))")
        exit(1)
    }
    if let textDir { try FileManager.default.createDirectory(at: textDir, withIntermediateDirectories: true) }
    var lists: [[FoundTerm]] = []
    var read: [URL] = []
    var rows: [[String: Any]] = []
    for file in files {
        let name = file.lastPathComponent
        var clock = Date()
        let text: String
        do {
            text = try await DocumentText.read(file, language: language)
        } catch {
            log("\(name): not read (\(error))")
            rows.append(["file": name, "error": "\(error)"])
            continue
        }
        let readS = Date().timeIntervalSince(clock)
        if let textDir {
            try text.write(to: textDir.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        }
        clock = Date()
        let found: [FoundTerm]
        var verdicts: [TermVerdict] = []
        let rulesS: Double, modelS: Double, rulesCount: Int
        if useModel {
            let rules = RulesDone()
            (found, verdicts) = try await Glossary.find(
                text, pieces: pieces, language: language, model: model, rulesFound: { rules.set($0.count) })
            let total = Date().timeIntervalSince(clock)
            rulesS = rules.value.map { $0.at.timeIntervalSince(clock) } ?? total
            modelS = total - rulesS
            rulesCount = rules.value?.count ?? found.count
        } else {
            found = Glossary.rules(text, pieces: pieces, language: language)
            rulesS = Date().timeIntervalSince(clock)
            modelS = 0
            rulesCount = found.count
        }
        lists.append(found)
        read.append(file)
        let fromModel = found.filter { $0.reason == .model }.count
        rows.append([
            "file": name, "characters": text.count, "words": text.split(whereSeparator: \.isWhitespace).count,
            "terms": found.count, "rules": rulesCount, "from_model": fromModel,
            "reasons": Dictionary(grouping: found, by: { label($0.reason) }).mapValues(\.count),
            "verdicts": Dictionary(grouping: verdicts, by: \.verdict).mapValues(\.count),
            "read_s": readS, "rules_s": rulesS, "model_s": modelS,
        ])
        log(String(format: "%@: %d words found (%d from the model); read %.2f s, rules %.2f s, model %.1f s",
                   name, found.count, fromModel, readS, rulesS, modelS))
    }
    // --model-only: the words only the model found (the rules' are left out).
    let merged = Glossary.merge(modelOnly ? lists.map { $0.filter { $0.reason == .model } } : lists)
    if let out {
        let header = read.map { "# \($0.lastPathComponent)" }
        try ((header + merged.map(\.text)).joined(separator: "\n") + "\n")
            .write(toFile: out, atomically: true, encoding: .utf8)
    }
    if let summary {
        try json([
            "language": language.code, "model": useModel, "model_only": modelOnly, "files": rows,
            "merged": merged.count,
            "merged_reasons": Dictionary(grouping: merged, by: { label($0.reason) }).mapValues(\.count),
        ] as [String: Any]).write(toFile: summary, atomically: true, encoding: .utf8)
    }
    log("\(merged.count) words from \(read.count) of \(files.count) documents")
}
