import Foundation
import Testing
@testable import SttKit

struct AudioMixerTests {
    let chunk = 1_600

    @Test func withoutMacSoundTheMicrophoneIsUnchanged() {
        var mixer = AudioMixer()
        let mic = (0..<chunk).map { Float($0) / Float(chunk) * 0.5 }
        #expect(mixer.mix(mic) == mic)
    }

    @Test func macSoundIsMixedInOnce100msWaits() {
        var mixer = AudioMixer()
        mixer.addSystem(Array(repeating: 0.25, count: 800))
        // 50 ms is not enough yet.
        #expect(mixer.mix(Array(repeating: 0.1, count: 160)) == Array(repeating: 0.1, count: 160))
        mixer.addSystem(Array(repeating: 0.25, count: 800))
        let out = mixer.mix(Array(repeating: 0.1, count: 160))
        #expect(out.allSatisfy { abs($0 - 0.35) < 1e-6 })
        #expect(mixer.buffered == 1_600 - 160)
    }

    @Test func runningShortGivesSilenceAndWaitsAgain() {
        var mixer = AudioMixer()
        mixer.addSystem(Array(repeating: 0.5, count: 1_600))
        let out = mixer.mix(Array(repeating: 0, count: 2_000))
        #expect(out[..<1_600].allSatisfy { $0 == 0.5 })
        #expect(out[1_600...].allSatisfy { $0 == 0 })
        // Waiting for 100 ms again: 50 ms isn't mixed in.
        mixer.addSystem(Array(repeating: 0.5, count: 800))
        #expect(mixer.mix(Array(repeating: 0, count: 100)).allSatisfy { $0 == 0 })
    }

    @Test func moreThan300msWaitingDropsTheOldest() {
        var mixer = AudioMixer()
        mixer.addSystem(Array(repeating: 0.1, count: 4_000))
        mixer.addSystem(Array(repeating: 0.2, count: 1_600))
        #expect(mixer.buffered == AudioMixer.startSamples)
        // What is left is the newest sound.
        #expect(mixer.mix(Array(repeating: 0, count: 1_600)).allSatisfy { abs($0 - 0.2) < 1e-6 })
    }

    @Test func loudMomentsBendInsteadOfClipping() {
        #expect(AudioMixer.limit(0.5) == 0.5)
        #expect(AudioMixer.limit(-0.8) == -0.8)
        let loud = AudioMixer.limit(1.8)
        #expect(loud < 1 && loud > 0.95)
        #expect(AudioMixer.limit(-1.8) == -loud)
        #expect(AudioMixer.limit(0.9) < 0.9 && AudioMixer.limit(0.9) > AudioMixer.limit(0.85))
    }

    @Test func aResetForgetsWaitingSound() {
        var mixer = AudioMixer()
        mixer.addSystem(Array(repeating: 0.3, count: 3_000))
        mixer.reset()
        #expect(mixer.buffered == 0)
        #expect(mixer.mix(Array(repeating: 0, count: 100)).allSatisfy { $0 == 0 })
    }
}

/// A capture that can't start, like the Mac's sound without a tap.
final class BrokenCapture: AudioCapture, @unchecked Sendable {
    func start() throws -> AsyncThrowingStream<[Float], Error> { throw SystemAudioError.unavailable(-1) }
    func pause() {}
    func resume() throws {}
    func stop() {}
}

/// A capture that delivers what the test sends, when the test sends it.
final class SentCapture: AudioCapture {
    private let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()

    func send(_ samples: [Float]) { continuation.yield(samples) }
    func start() throws -> AsyncThrowingStream<[Float], Error> { stream }
    func pause() {}
    func resume() throws {}
    func stop() { continuation.finish() }
}

struct MeetingCaptureTests {
    func collect(_ capture: MeetingCapture, samples: Int) async throws -> [Float] {
        var out: [Float] = []
        for try await chunk in try capture.start() {
            out += chunk
            if out.count >= samples { break }
        }
        capture.stop()
        return out
    }

    @Test(.timeLimit(.minutes(10))) func mixesTheMicrophoneAndTheMacsSound() async throws {
        let microphone = SentCapture(), mac = SentCapture()
        let capture = MeetingCapture(microphone: microphone, system: mac)
        let stream = try capture.start()
        #expect(capture.macSoundHeard == false)
        // As much of the Mac's sound as may wait, and only then the microphone: two that play side
        // by side get their turn at any moment.
        mac.send(Array(repeating: 0.2, count: 4_800))
        while capture.macSoundHeard == false { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<3 { microphone.send(Array(repeating: 0.1, count: 1_600)) }
        capture.stop()
        var out: [Float] = []
        for try await chunk in stream { out += chunk }
        #expect(out.count == 4_800)
        #expect(out.allSatisfy { abs($0 - 0.3) < 1e-5 })
    }

    @Test func withoutTheMacsSoundItIsTheMicrophoneAlone() async throws {
        let voice = (0..<8_000).map { Float($0 % 100) / 200 }
        let capture = MeetingCapture(microphone: FakeAudioCapture(samples: voice), system: BrokenCapture())
        let out = try await collect(capture, samples: voice.count)
        #expect(Array(out.prefix(voice.count)) == voice)
        #expect(capture.macSoundHeard == false)
    }

    @Test func aMicrophoneRecordingHasNoMacSound() {
        #expect(FakeAudioCapture(samples: []).macSoundHeard == nil)
    }
}

struct RecordingSourceTests {
    let base: URL = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitSource-\(UUID().uuidString)")

    @Test func aMeetingKeepsItsSource() async throws {
        let store = RecordingStore(baseDirectory: base)
        let meeting = try await store.addRecording(title: "Overleg", source: .meeting)
        let plain = try await store.addRecording(title: "Gesprek")
        let all = await store.all()
        #expect(all.first { $0.id == meeting.id }?.source == .meeting)
        #expect(all.first { $0.id == plain.id }?.source == nil)
    }

    @Test func anOlderRecordingWithoutASourceStillReads() throws {
        let json = """
            {"id":"6B1F7C1E-2B9B-4E3C-9E0A-1D2C3B4A5F60","title":"Oud","createdAt":"2026-12-01T10:00:00Z",
             "importedAt":"2026-12-01T10:00:00Z","duration":12,"audioFileName":"audio.m4a",
             "originalFileName":"","state":"ready","wordCount":3}
            """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let recording = try decoder.decode(Recording.self, from: Data(json.utf8))
        #expect(recording.source == nil)
    }
}
