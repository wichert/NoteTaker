import FluidAudio
import Foundation
import SttKit

/// The `voices` mode (see the top of main.swift): each speaker's voice embeddings in each file.
///
/// FluidAudio's manager with the settings of SttKit's `FluidSpeakerEngine`, used directly, because
/// the engine leaves out the embeddings the speaker pass already makes (`speakerDatabase`).
func voices(files: [URL], out: URL, rttm: URL?, window: Double, models: URL, scratch: URL) async throws {
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let manager = OfflineDiarizerManager(config: .default)
    manager.initialize(models: try await OfflineDiarizerModels.load(from: models))
    for file in files {
        let id = String(file.lastPathComponent.split(separator: ".").first ?? "")
        let samples = try await decode16k(file, scratch: scratch)
        let secs = Double(samples.count) / 16_000
        let clock = Date()
        var turns: [(start: Double, end: Double, speaker: String)]
        var centroids: [String: [Float]] = [:]
        if let rttm {
            turns = try readRttm(rttm.appendingPathComponent("\(id).rttm"))
        } else {
            let result = try await manager.process(audio: samples)
            turns = result.segments.map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds), $0.speakerId) }
            centroids = result.speakerDatabase ?? [:]
        }
        let turnsS = Date().timeIntervalSince(clock)
        turns = alone(turns.map { ($0.start, min($0.end, secs), $0.speaker) })
        // Windows of about `window` seconds, as the core cuts utterances for the live labels.
        let windows = turns.flatMap { turn -> [(start: Double, end: Double, speaker: String)] in
            let length = turn.end - turn.start
            guard length >= 1 else { return [] }
            let n = max(1, (length / window).rounded())
            return stride(from: 0, to: n, by: 1).map {
                (turn.start + length * $0 / n, turn.start + length * ($0 + 1) / n, turn.speaker)
            }
        }
        let embeddings = windows.isEmpty ? [] : try await manager.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: samples), spans: windows.map { $0.start..<$0.end })
        let rounded = { (v: [Float]) in v.map { (Double($0) * 1e4).rounded() / 1e4 } }
        try json([
            "id": id, "audio_s": secs, "turns_s": turnsS,
            "embed_s": Date().timeIntervalSince(clock) - turnsS,
            "turns": turns.map { [$0.start, $0.end, $0.speaker] as [Any] },
            "centroids": centroids.mapValues(rounded),
            "windows": zip(windows, embeddings).map {
                ["start": $0.start, "end": $0.end, "speaker": $0.speaker, "v": rounded($1)] as [String: Any]
            },
        ]).write(to: out.appendingPathComponent("\(id).json"), atomically: true, encoding: .utf8)
        log(String(format: "%@: %.1f min, %d speakers, %d windows, %.1fs", id, secs / 60,
                   Set(turns.map(\.speaker)).count, windows.count, Date().timeIntervalSince(clock)))
    }
}

/// The turns of an RTTM file.
private func readRttm(_ url: URL) throws -> [(start: Double, end: Double, speaker: String)] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap {
        let c = $0.split(separator: " ")
        guard c.count > 7, c[0] == "SPEAKER", let start = Double(c[3]), let length = Double(c[4]) else { return nil }
        return (start, start + length, String(c[7]))
    }
}

/// The parts of the turns in which nobody else speaks.
private func alone(
    _ turns: [(start: Double, end: Double, speaker: String)]
) -> [(start: Double, end: Double, speaker: String)] {
    turns.flatMap { turn -> [(start: Double, end: Double, speaker: String)] in
        var parts = [(turn.start, turn.end)]
        for other in turns where other.speaker != turn.speaker && other.start < turn.end && other.end > turn.start {
            parts = parts.flatMap { [($0.0, min($0.1, other.start)), (max($0.0, other.end), $0.1)] }
                .filter { $0.1 > $0.0 }
        }
        return parts.map { ($0.0, $0.1, turn.speaker) }
    }.sorted { $0.start < $1.start }
}
