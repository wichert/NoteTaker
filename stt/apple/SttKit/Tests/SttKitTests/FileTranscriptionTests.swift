import AVFoundation
import Foundation
import Testing
@testable import SttKit

struct FileTranscriptionTests {
    let dir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitTests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Writes `seconds` of a 440 Hz tone, with 1 s of silence every other second, as a 44.1 kHz stereo WAV.
    func writeWav(seconds: Int) throws -> URL {
        let url = dir.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(44_100 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for ch in 0..<2 {
            let p = buffer.floatChannelData![ch]
            for i in 0..<Int(frames) {
                let loud = (i / 44_100) % 2 == 1
                p[i] = loud ? 0.3 * sin(Float(i) * 2 * .pi * 440 / 44_100) : 0
            }
        }
        try file.write(from: buffer)
        return url
    }

    @Test func decodesToSixteenKilohertzMono() async throws {
        let wav = try writeWav(seconds: 4)
        let raw = dir.appendingPathComponent("audio.f32")
        let progress = Locked<[Double]>([])
        let n = try await AudioDecoder.decode(wav, to: raw) { p in progress.mutate { $0.append(p) } }
        #expect(abs(n - 64_000) < 200)
        let audio = try RawAudioFile(url: raw)
        #expect(audio.sampleCount == n)
        let silent = try audio.read(1_000..<15_000), loud = try audio.read(17_000..<31_000)
        #expect(silent.map(abs).max()! < 0.01)
        #expect(loud.map(abs).max()! > 0.2)
        #expect(progress.value.last == 1)
        #expect(try await AudioDecoder.duration(of: wav) == 4)
    }

    /// Pieces of a raw file, also from several threads at once, are what was written; a range past
    /// the end is clamped, and half a last sample left out.
    @Test func readsARawFilePieceByPiece() async throws {
        let samples = (0..<100_000).map { Float($0) }
        let raw = dir.appendingPathComponent("raw.f32")
        try (samples.withUnsafeBytes { Data($0) } + Data([1, 2])).write(to: raw)
        let audio = try RawAudioFile(url: raw)
        #expect(audio.sampleCount == samples.count)
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for start in stride(from: 0, to: samples.count, by: 1_237) {
                group.addTask {
                    let range = start..<(start + 5_000)
                    return try audio.read(range) == Array(samples[range.clamped(to: 0..<samples.count)])
                }
            }
            for try await same in group { #expect(same) }
        }
        #expect(try audio.read(samples.count..<(samples.count + 10)).isEmpty)
        #expect(throws: (any Error).self) { try RawAudioFile(url: dir.appendingPathComponent("none.f32")) }
    }

    /// More decodes at once than the Mac has cores: reading must not block Swift's shared threads,
    /// which AVFoundation needs to produce the audio.
    @Test func decodesManyFilesAtOnce() async throws {
        let wav = try writeWav(seconds: 4)
        let count = ProcessInfo.processInfo.activeProcessorCount * 2 + 2
        let samples = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<count {
                group.addTask { try await AudioDecoder.decode(wav, to: dir.appendingPathComponent("many-\(i).f32")) }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        #expect(samples.count == count)
        #expect(Set(samples).count == 1)
        #expect(abs(samples[0] - 4 * 16_000) < 160)
    }

    @Test func rejectsFilesWithoutSound() async throws {
        let text = dir.appendingPathComponent("notes.txt")
        try "geen geluid".write(to: text, atomically: true, encoding: .utf8)
        await #expect(throws: (any Error).self) {
            try await AudioDecoder.decode(text, to: dir.appendingPathComponent("x.f32"))
        }
    }

    @Test func transcribesAFileWithVoiceActivitySegments() async throws {
        let audio = InMemoryAudio(syntheticAudio(seconds: 120, seed: 7))
        var progress: [Double] = []
        var finals = 0
        var result: Transcript?
        var stats: SessionHost.Stats?
        for try await event in FileTranscription.transcribe(audio, asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector()) {
            switch event {
            case .progress(let p): progress.append(p)
            case .transcript(.finalized): finals += 1
            case .transcript: break
            case .finished(let t, let s): result = t; stats = s
            }
        }
        let transcript = try #require(result)
        #expect(finals > 5)
        #expect(transcript.segments.count == finals)
        #expect(stats?.liveJobs == 0)
        #expect(stats!.vadJobs > 0)
        #expect(progress.first == 0 && progress.last == 1 && progress == progress.sorted())
        #expect(zip(transcript.segments, transcript.segments.dropFirst()).allSatisfy { $0.end <= $1.start })
        #expect(abs(transcript.duration - 120) < 0.01)
        // stored and read back unchanged
        #expect(try transcriptFromJson(json: transcriptToJson(transcript: transcript)) == transcript)
    }

    @Test func vadConfigNeedsADetector() {
        #expect(throws: SessionHostError.noVoiceActivityDetector) {
            try SessionHost(asr: FakeAsrEngine(), config: importConfig())
        }
    }
}

final class Locked<T>: @unchecked Sendable {
    private var v: T
    private let lock = NSLock()
    init(_ v: T) { self.v = v }
    var value: T { lock.withLock { v } }
    func mutate(_ f: (inout T) -> Void) { lock.withLock { f(&v) } }
}
