// Apple host for the spike: FluidAudio (Parakeet v3 on Core ML) as the engine, stt-core via UniFFI.
//
//   apple-bench fleurs --tsv T --audio-dir D --out O --models M [--limit N] [--direct]
//   apple-bench concat --tsv T --audio-dir D --out O --models M [--limit N] [--gap 1.0]

import FluidAudio
import Foundation
import SttKit

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

func flag(_ name: String) -> Bool { CommandLine.arguments.contains(name) }

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

struct Row { let file: String; let raw: String; let norm: String }

func readTsv(_ path: String, limit: Int) throws -> [Row] {
    let rows = try String(contentsOfFile: path, encoding: .utf8)
        .split(separator: "\n")
        .compactMap { line -> Row? in
            let c = line.split(separator: "\t", omittingEmptySubsequences: false)
            return c.count >= 4 ? Row(file: String(c[1]), raw: String(c[2]), norm: String(c[3])) : nil
        }
    return Array(rows.prefix(limit))
}

func json(_ obj: Any) -> String {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(data: data, encoding: .utf8)!
}

/// FluidAudio's Parakeet v3 as an stt-core engine.
final class Engine {
    let asr: AsrManager
    let layers: Int

    init(modelsDir: URL) async throws {
        let models = try await AsrModels.downloadAndLoad(to: modelsDir, version: .v3)
        asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        layers = await asr.decoderLayerCount
        // Warm-up: the first call compiles the Core ML models.
        _ = try await transcribe([Float](repeating: 0, count: 16_000))
    }

    func transcribe(_ samples: [Float]) async throws -> ASRResult {
        var state = TdtDecoderState.make(decoderLayers: layers)
        return try await asr.transcribe(samples, decoderState: &state)
    }

    func run(_ job: AsrJob, audio: [Float]) async throws -> AsrResult {
        let end = min(Int(job.endSample), audio.count)
        let start = min(Int(job.contextStartSample), end)
        let r = try await transcribe(Array(audio[start..<end]))
        let tokens = (r.tokenTimings ?? []).map {
            Token(text: $0.token, start: $0.startTime, end: $0.endTime, confidence: $0.confidence)
        }
        return AsrResult(kind: .sentencePiece, tokens: tokens)
    }
}

/// Drives one SttCore: pushes audio in 20 ms chunks and runs its work items.
final class Driver {
    let core: SttCore
    let engine: Engine
    let audio: [Float]
    var finals: [Segment] = []
    var jobs = 0
    var liveJobs = 0
    var engineTime = 0.0
    var coreTime = 0.0

    init(engine: Engine, audio: [Float], config: CoreConfig) {
        self.engine = engine
        self.audio = audio
        core = SttCore(config: config)
    }

    func handle(_ outs: [Output]) async throws {
        var queue = outs
        while let o = queue.popLast() {
            switch o {
            case .runAsr(let job):
                jobs += 1
                if job.pass == .live { liveJobs += 1 }
                let t = Date()
                let res = try await engine.run(job, audio: audio)
                engineTime += Date().timeIntervalSince(t)
                let t2 = Date()
                queue.append(contentsOf: core.submitAsr(jobId: job.jobId, result: res))
                coreTime += Date().timeIntervalSince(t2)
            case .segmentFinalized(let segment):
                finals.append(segment)
            default:
                break
            }
        }
    }

    func run() async throws {
        var i = 0
        while i < audio.count {
            let end = min(i + 320, audio.count)
            let t = Date()
            let outs = core.pushAudio(samples: Array(audio[i..<end]))
            coreTime += Date().timeIntervalSince(t)
            try await handle(outs)
            i = end
        }
        try await handle(core.finish())
        finals.sort { $0.id < $1.id }
    }

    var text: String { finals.flatMap { $0.sentences.map(\.text) }.joined(separator: " ") }
}

@main
struct AppleBench {
    static func main() async throws {
        let mode = CommandLine.arguments.dropFirst().first ?? ""
        guard ["fleurs", "concat"].contains(mode), let tsv = arg("--tsv"), let dir = arg("--audio-dir"),
              let out = arg("--out"), let modelsPath = arg("--models")
        else {
            log("usage: apple-bench fleurs|concat --tsv T --audio-dir D --out O --models M [--limit N] [--direct] [--gap S]")
            exit(2)
        }
        let rows = try readTsv(tsv, limit: arg("--limit").flatMap(Int.init) ?? Int.max)
        let tLoad = Date()
        let engine = try await Engine(modelsDir: URL(fileURLWithPath: modelsPath))
        log("models loaded and warmed up in \(String(format: "%.1f", Date().timeIntervalSince(tLoad)))s")
        let converter = AudioConverter()
        var cfg = defaultConfig()
        if !flag("--live") { cfg.liveIntervalMs = 0 }

        if mode == "fleurs" {
            var lines: [String] = []
            var audioTotal = 0.0, engineTotal = 0.0, directTotal = 0.0
            for (n, row) in rows.enumerated() {
                let audio = try converter.resampleAudioFile(path: dir + "/" + row.file)
                let d = Driver(engine: engine, audio: audio, config: cfg)
                try await d.run()
                let secs = Double(audio.count) / 16_000
                audioTotal += secs
                engineTotal += d.engineTime
                var rec: [String: Any] = [
                    "id": row.file, "ref": row.raw, "ref_norm": row.norm, "hyp": d.text,
                    "audio_s": secs, "engine_s": d.engineTime, "core_s": d.coreTime,
                    "segments": d.finals.count, "jobs": d.jobs,
                    "sentences": d.finals.flatMap { $0.sentences.map { ["start": $0.start, "end": $0.end, "text": $0.text] } },
                ]
                if flag("--direct") {
                    let t = Date()
                    let r = try await engine.transcribe(audio)
                    directTotal += Date().timeIntervalSince(t)
                    rec["hyp_direct"] = r.text
                }
                lines.append(json(rec))
                if (n + 1) % 50 == 0 { log("\(n + 1)/\(rows.count) utterances") }
            }
            try (lines.joined(separator: "\n") + "\n").write(toFile: out, atomically: true, encoding: .utf8)
            log(json(["utterances": rows.count, "audio_s": audioTotal, "engine_s": engineTotal,
                      "rtfx_via_core": audioTotal / engineTotal, "direct_s": directTotal]))
        } else {
            let gap = Double(arg("--gap") ?? "1.0") ?? 1.0
            var audio: [Float] = []
            var reference: [String] = []
            for row in rows {
                audio += try converter.resampleAudioFile(path: dir + "/" + row.file)
                audio += [Float](repeating: 0, count: Int(gap * 16_000))
                reference.append(row.raw)
            }
            let secs = Double(audio.count) / 16_000
            log("concatenated \(rows.count) utterances: \(String(format: "%.1f", secs / 60)) min")
            let d = Driver(engine: engine, audio: audio, config: cfg)
            let t = Date()
            try await d.run()
            let wall = Date().timeIntervalSince(t)
            let maxSeg = d.finals.map { $0.end - $0.start }.max() ?? 0
            let summary: [String: Any] = [
                "audio_s": secs, "wall_s": wall, "engine_s": d.engineTime, "core_s": d.coreTime, "rtfx": secs / wall,
                "jobs": d.jobs, "live_jobs": d.liveJobs, "final_segments": d.finals.count, "max_segment_s": maxSeg,
                "ref": reference.joined(separator: " "), "hyp": d.text,
            ]
            try json(summary).write(toFile: out, atomically: true, encoding: .utf8)
            log(String(format: "audio %.1f min, wall %.1fs (rtfx %.1f), engine %.1fs, core %.3fs, %d segments, max %.1fs",
                       secs / 60, wall, secs / wall, d.engineTime, d.coreTime, d.finals.count, maxSeg))
        }
    }
}
