// apple-eval: the app's transcription pipeline on evaluation sets, for eval/wer.py.
//
//   apple-eval concat --tsv T --audio-dir D --out O.json [--gap 1.0] [--limit N] [--models DIR]
//       All utterances, joined with `gap` s of silence, written as one WAV file and imported like a
//       user's file (decode → VAD → final pass). Output: {ref, hyp, audio_s, wall_s, rtfx, ...}.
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
//       verdict and gain, the suggestions kept, and timings. eval/suggest.py scores it.
// --keep DIR (concat): also writes DIR/transcript.json, DIR/audio-16k.f32 and
//     DIR/utterances.json (each utterance's start and end in the joined audio, and its reference).
// --vocabulary FILE (concat, fleurs, live, suggest): a word list, one term per line, alternatives after `|`.
// --vocabulary-boost B (concat, fleurs, live, correct): how much worse a term may score and still be
//     written (default 4).
// --models: the app's support folder (default ~/Library/Application Support/Note Taker).
import AVFoundation
import Foundation
import SttKit

func arg(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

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
    return try MappedAudioFile(url: raw).read(0..<Int.max)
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
/// Memory and what macOS weighs under memory pressure. Mapped model files count only as far as
/// they are resident and dirty.
func footprintMB() -> (now: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
}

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
func record(
    _ samples: ArraySlice<Float>, into live: LiveRecording, store: RecordingStore, speed: Double, killAfter: Double?,
    reportEvery: Double, rows: [Row], extra: [String: Any], out: String, engines: Engines, suggest: Bool = false
) async throws {
    let capture = FakeAudioCapture(samples: Array(samples), speed: speed)
    let stream = try capture.start()
    let target = await live.status.duration + Double(samples.count) / 16_000
    let start = Date()
    let monitor = Task { () -> [Report] in
        var reports: [Report] = []
        var next = reportEvery
        for await event in live.events {
            guard case .status(let s) = event else { continue }
            if let killAfter, s.duration >= killAfter {
                log(String(format: "killing myself at %.1f s recorded", s.duration))
                kill(getpid(), SIGKILL)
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
        return reports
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
    let reports = await monitor.value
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
    ]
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
        let audio = try MappedAudioFile(url: store.analysisURL(for: done.id))
        let t0 = Date(), c0 = cpuSeconds()
        let found = try await Suggestions.find(
            transcript, terms: [], audio: audio, asr: engines.asr, model: FoundationLanguageModel())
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

@main
struct AppleEval {
    static func main() async throws {
        let mode = CommandLine.arguments.dropFirst().first ?? ""
        if mode == "correct" {
            guard let dir = arg("--dir"), let tasks = arg("--tasks"), let out = arg("--out") else {
                log("usage: apple-eval correct --dir DIR --tasks T.json --out O.json [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let engines = try await SpeechModels(baseDirectory: base).load { _ in }
            try await correct(
                dir: URL(fileURLWithPath: dir), tasks: URL(fileURLWithPath: tasks), out: out, asr: engines.asr,
                boost: arg("--vocabulary-boost").flatMap(Float.init) ?? correctionBoost())
            return
        }
        if mode == "suggest" {
            guard let dir = arg("--dir"), let out = arg("--out") else {
                log("usage: apple-eval suggest --dir DIR --out O.json [--vocabulary FILE] [--limit-words N] [--models DIR]")
                exit(2)
            }
            let base = arg("--models").map { URL(fileURLWithPath: $0) } ?? SpeechModels.defaultBaseDirectory
            let engines = try await SpeechModels(baseDirectory: base).load { _ in }
            let terms = try arg("--vocabulary").map {
                WordList.parse(text: try String(contentsOfFile: $0, encoding: .utf8)).map(\.term)
            } ?? []
            try await suggest(
                dir: URL(fileURLWithPath: dir), out: out, terms: terms, asr: engines.asr,
                limitWords: arg("--limit-words").flatMap(Int.init))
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
            log("usage: apple-eval concat|fleurs|live|resume --tsv T --audio-dir D --out O [--gap S] [--limit N] [--models DIR]")
            log("       live: [--speed X] [--store DIR] [--kill-after S] [--report-every S]; resume: --store DIR [--finish]")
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
        let wordList = try arg("--vocabulary").map { WordList.parse(text: try String(contentsOfFile: $0, encoding: .utf8)) } ?? []
        if !wordList.isEmpty { log("word list: \(wordList.count) terms") }
        let boost = arg("--vocabulary-boost").flatMap(Float.init)
        func tuned(_ config: CoreConfig) -> CoreConfig? {
            guard let boost else { return nil }
            var config = config.with(wordList: wordList)
            config.vocabularyBoost = boost
            return config
        }

        if mode == "live" {
            var audio = try await concatenate(rows, dir: dir, gap: gap, scratch: scratch)
            var extra: [String: Any] = [:]
            if let echo = arg("--echo") {
                let parts = echo.split(separator: ",").compactMap { Double($0) }
                let ms = parts.first ?? 40, db = parts.count > 1 ? parts[1] : -12
                audio = withEcho(audio, delayMs: ms, db: db)
                extra = ["echo_ms": ms, "echo_db": db]
                log(String(format: "echo: %.0f ms later, %.0f dB", ms, db))
            }
            let recording = try await store.addRecording(title: "apple-eval live", wordList: wordList)
            let live = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: .record, config: tuned(liveConfig()),
                space: CommandLine.arguments.contains("--no-space-check") ? DiskSpace { _ in nil } : .system)
            try await record(
                audio[...], into: live, store: store, speed: speed, killAfter: arg("--kill-after").flatMap(Double.init),
                reportEvery: reportEvery, rows: rows, extra: extra, out: out, engines: engines,
                suggest: CommandLine.arguments.contains("--suggest"))
        } else if mode == "resume" {
            let audio = try await concatenate(rows, dir: dir, gap: gap, scratch: scratch)
            guard let recording = await store.all().first(where: { $0.state == .recording }) else {
                log("no interrupted recording in --store")
                exit(1)
            }
            let journal = (try? String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8)) ?? ""
            let state = readJournal(text: journal)
            let recorded = try AppendableAudioFile(url: store.analysisURL(for: recording.id)).sampleCount
            let extra: [String: Any] = [
                "interrupted_at_s": Double(recorded) / 16_000,
                "resumed_from_s": Double(state.checkpoint?.resumeSample ?? 0) / 16_000,
                "kept_segments": state.segments.count,
            ]
            log(String(format: "interrupted at %.1f s; journal resumes from %.1f s with %d final segments",
                       Double(recorded) / 16_000, Double(state.checkpoint?.resumeSample ?? 0) / 16_000, state.segments.count))
            let finishing = arg("--finish") != nil || CommandLine.arguments.contains("--finish")
            let live = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: finishing ? .finish : .record)
            try await record(
                audio[min(recorded, audio.count)...].prefix(finishing ? 0 : .max), into: live, store: store, speed: speed,
                killAfter: nil, reportEvery: reportEvery, rows: rows, extra: extra, out: out, engines: engines,
                suggest: CommandLine.arguments.contains("--suggest"))
        } else if mode == "concat" {
            var (audio, bounds) = try await concatenateWithBounds(rows, dir: dir, gap: gap, scratch: scratch)
            let wav = scratch.appendingPathComponent("concat.wav")
            try writeWav(audio, to: wav)
            let secs = Double(audio.count) / 16_000
            audio = []

            let recording = try await store.add(copying: wav, wordList: wordList)
            let start = Date()
            var finished: Recording?
            var lastLogged = 0.0
            for try await event in RecordingImport.run(
                recording, store: store, engines: engines, config: tuned(importConfig())) {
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
            for (n, row) in rows.enumerated() {
                let samples = try await decode16k(URL(fileURLWithPath: dir).appendingPathComponent(row.file), scratch: scratch)
                let start = Date()
                var transcript: Transcript?
                for try await event in FileTranscription.transcribe(
                    InMemoryAudio(samples), asr: engines.asr, vad: engines.vad,
                    config: tuned(importConfig()) ?? importConfig().with(wordList: wordList)) {
                    if case .finished(let t, _) = event { transcript = t }
                }
                let wall = Date().timeIntervalSince(start)
                let secs = Double(samples.count) / 16_000
                audioTotal += secs
                wallTotal += wall
                lines.append(try json([
                    "id": row.file, "ref": row.ref, "hyp": transcript.map(text) ?? "",
                    "audio_s": secs, "wall_s": wall, "segments": transcript?.segments.count ?? 0,
                ]))
                if (n + 1) % 50 == 0 { log("\(n + 1)/\(rows.count) utterances") }
            }
            try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
            log(String(format: "%d utterances, %.1f min audio, %.1fs (%.1f× real time)",
                       rows.count, audioTotal / 60, wallTotal, audioTotal / wallTotal))
        }
    }
}

/// `apple-eval correct`: each task's fix searched in a kept transcript (see the header).
func correct(dir: URL, tasks: URL, out: String, asr: any AsrEngine, boost: Float) async throws {
    let transcript = try transcriptFromJson(
        json: String(contentsOf: dir.appendingPathComponent("transcript.json"), encoding: .utf8))
    let audio = try MappedAudioFile(url: dir.appendingPathComponent("audio-16k.f32"))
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
        let search = try await Corrections.search(transcript, edit: edit, audio: audio, asr: asr, boost: boost)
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
func suggest(dir: URL, out: String, terms: [Term], asr: any AsrEngine, limitWords: Int?) async throws {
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
    let audio = try MappedAudioFile(url: dir.appendingPathComponent("audio-16k.f32"))
    let model = FoundationLanguageModel()
    guard model.isAvailable else {
        log("Apple Intelligence is not available here, or does not support Dutch")
        exit(1)
    }
    let start = Date()
    let result = try await Suggestions.find(transcript, terms: terms, audio: audio, asr: asr, model: model)
    let wall = Date().timeIntervalSince(start)
    let kind = { (k: SuggestionKind) in k == .model ? "model" : "spelling" }
    let output: [String: Any] = [
        "audio_s": transcript.segments.last?.end ?? 0,
        "words": transcript.segments.reduce(0) { $0 + $1.sentences.reduce(0) { $0 + $1.words.count } },
        "wall_s": wall, "model_s": result.modelSeconds, "scoring_s": result.scoringSeconds,
        "min_gain": suggestionMinGain(),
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
