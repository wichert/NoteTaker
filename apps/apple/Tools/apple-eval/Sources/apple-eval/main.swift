// apple-eval: the app's transcription pipeline on evaluation sets, for eval/wer.py.
//
//   apple-eval concat --tsv T --audio-dir D --out O.json [--gap 1.0] [--limit N] [--models DIR]
//       All utterances, joined with `gap` s of silence, written as one WAV file and imported like a
//       user's file (decode → VAD → final pass). Output: {ref, hyp, audio_s, wall_s, rtfx, ...}.
//   apple-eval fleurs --tsv T --audio-dir D --out O.jsonl [--limit N] [--models DIR]
//       Each utterance as its own file. Output: one {id, ref, hyp, ...} line per utterance.
//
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

@main
struct AppleEval {
    static func main() async throws {
        let mode = CommandLine.arguments.dropFirst().first ?? ""
        guard ["concat", "fleurs"].contains(mode), let tsv = arg("--tsv"), let dir = arg("--audio-dir"), let out = arg("--out")
        else {
            log("usage: apple-eval concat|fleurs --tsv T --audio-dir D --out O [--gap S] [--limit N] [--models DIR]")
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
        let store = RecordingStore(baseDirectory: scratch)

        if mode == "concat" {
            let gap = Double(arg("--gap") ?? "1.0") ?? 1.0
            var audio: [Float] = []
            for row in rows {
                audio += try await decode16k(URL(fileURLWithPath: dir).appendingPathComponent(row.file), scratch: scratch)
                audio += [Float](repeating: 0, count: Int(gap * 16_000))
            }
            let wav = scratch.appendingPathComponent("concat.wav")
            try writeWav(audio, to: wav)
            let secs = Double(audio.count) / 16_000
            log(String(format: "concatenated %d utterances: %.1f min", rows.count, secs / 60))
            audio = []

            let recording = try await store.add(copying: wav)
            let start = Date()
            var finished: Recording?
            var lastLogged = 0.0
            for try await event in RecordingImport.run(recording, store: store, engines: engines) {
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
                "max_segment_s": maxSeg, "words": finished.wordCount,
                "ref": rows.map(\.ref).joined(separator: " "), "hyp": text(transcript),
            ]
            try json(summary).write(toFile: out, atomically: true, encoding: .utf8)
            log(String(format: "audio %.1f min, wall %.1fs (%.1f× real time), %d segments, longest %.1fs",
                       secs / 60, wall, secs / wall, transcript.segments.count, maxSeg))
        } else {
            var lines: [String] = []
            var audioTotal = 0.0, wallTotal = 0.0
            for (n, row) in rows.enumerated() {
                let samples = try await decode16k(URL(fileURLWithPath: dir).appendingPathComponent(row.file), scratch: scratch)
                let start = Date()
                var transcript: Transcript?
                for try await event in FileTranscription.transcribe(InMemoryAudio(samples), asr: engines.asr, vad: engines.vad) {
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
