import CoreML
import Foundation
import Testing
@testable import SttKit

/// What the app's measuring mode reads from SttKit (ADR 0011 "Evidence").
struct MeasurementTests {
    let base: URL = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitMeasure-\(UUID().uuidString)")

    @Test func theFootprintIsKnownAndItsPeakIsNoLower() {
        let (now, peak) = ProcessMemory.footprint()
        #expect(now > 0)
        #expect(peak >= now)
        let mb = ProcessMemory.footprintMB()
        #expect(mb.now > 1 && mb.peak >= mb.now)
    }

    @Test func anImportSaysWhereItsTimeWent() async throws {
        let wav = try FileTranscriptionTests().writeWav(seconds: 6)
        let store = RecordingStore(baseDirectory: base)
        let added = try await store.add(copying: wav)
        let box = Box()
        var done: Recording?
        for try await event in RecordingImport.run(added, store: store, engines: .fake, timing: { box.set($0) }) {
            if case .finished(let r) = event { done = r }
        }
        #expect(done?.state == .ready)
        let timing = try #require(box.value)
        #expect(timing.decodeSeconds > 0)
        #expect(timing.transcriptionSeconds > 0)
        // The fake speaker engine told them apart alongside transcription.
        #expect(timing.speakerSeconds >= 0 && timing.speakerWaitSeconds >= 0)
        #expect(timing.stats.jobs > 0)
        #expect(timing.stats.speakerPassSeconds == timing.speakerSeconds)
    }

    /// The stand-in for a microphone reads a file piece by piece, so it doesn't count as the
    /// app's memory.
    @Test func theFakeMicrophoneReadsItsAudioAsItPlays() async throws {
        let samples = (0..<4_000).map(Float.init)
        let audio = Pieces(samples)
        let capture = FakeAudioCapture(audio: audio)
        var heard: [Float] = []
        for try await chunk in try capture.start() {
            heard += chunk
            if heard.count >= samples.count { capture.stop() }
        }
        #expect(heard == samples)
        #expect(audio.largest == 1_600)
    }

    @Test func theEncoderRunsWhereItIsAskedTo() {
        #expect(SpeechModels(baseDirectory: base).computeUnits["asr_encoder"] == "cpuAndNeuralEngine")
        let gpu = SpeechModels(baseDirectory: base, encoderComputeUnits: .cpuAndGPU)
        #expect(gpu.computeUnits["asr_encoder"] == "cpuAndGPU")
        #expect(gpu.computeUnits["asr_decoder_joint"] == "cpuAndNeuralEngine")
        #expect(SpeechModels.name(.all) == "all")
    }

    final class Pieces: AudioSource, @unchecked Sendable {
        private let audio: InMemoryAudio
        private let lock = NSLock()
        private var most = 0
        init(_ samples: [Float]) { audio = InMemoryAudio(samples) }
        var largest: Int { lock.withLock { most } }
        var sampleCount: Int { audio.sampleCount }
        func read(_ range: Range<Int>) -> [Float] {
            lock.withLock { most = max(most, range.count) }
            return audio.read(range)
        }
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: RecordingImport.Timing?
        var value: RecordingImport.Timing? { lock.withLock { stored } }
        func set(_ timing: RecordingImport.Timing) { lock.withLock { stored = timing } }
    }
}
