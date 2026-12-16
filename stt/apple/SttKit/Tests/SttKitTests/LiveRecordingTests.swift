import AVFoundation
import Foundation
import Testing
@testable import SttKit

/// Answers like the fake engine, but slowly, so transcription falls behind the recording.
struct SlowAsrEngine: AsrEngine {
    func transcribe(_ samples: [Float]) async throws -> AsrResult {
        try await Task.sleep(for: .milliseconds(20))
        return fakeAsr(numSamples: UInt64(samples.count))
    }

    var tokenPieces: [String] { fakePieces() }

    func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] {
        job.candidates.map { fakeScores(candidate: $0, preferWritten: false) }
    }
}

struct LiveRecordingTests {
    let base: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitLive-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    var store: RecordingStore { RecordingStore(baseDirectory: base) }
    let audio = syntheticAudio(seconds: 120, seed: 7)

    /// Feeds `samples` in 100 ms chunks, as the microphone does (but as fast as possible).
    func record(_ samples: ArraySlice<Float>, into live: LiveRecording) async throws {
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + 1_600, samples.endIndex)
            try await live.append(Array(samples[i..<end]))
            i = end
        }
    }

    /// What importing the same audio as a file gives: the reference for the final text.
    func reference(_ samples: [Float]) async throws -> [Segment] {
        for try await event in FileTranscription.transcribe(
            InMemoryAudio(samples), asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector()) {
            if case .finished(let transcript, _) = event { return transcript.segments }
        }
        Issue.record("no transcript")
        return []
    }

    func text(_ segments: [Segment]) -> [String] { segments.flatMap { $0.sentences.map(\.text) } }

    @Test func recordsAndFinishes() async throws {
        let recording = try await store.addRecording(title: "Overleg")
        let live = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await record(audio[...], into: live)
        let done = try await live.finish()
        #expect(done.state == .ready)
        #expect(abs(done.duration - 120) < 0.01)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(saved.segments.allSatisfy { $0.status == .final })
        #expect(text(saved.segments) == text(try await reference(audio)))
        #expect(done.wordCount == Int(transcriptWordCount(transcript: saved)))
        // Playback file written, journal gone.
        let m4a = try AVAudioFile(forReading: store.audioURL(for: done))
        #expect(abs(Double(m4a.length) / m4a.fileFormat.sampleRate - 120) < 0.2)
        #expect(!FileManager.default.fileExists(atPath: store.journalURL(for: recording.id).path))
        #expect(try await store.all().first?.state == .ready)
    }

    /// Records half, "crashes" once the first half is transcribed, and checks the journal kept it.
    func crashHalfway(engines: Engines = .fake) async throws -> Recording {
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: engines, mode: .record)
        try await record(audio[..<(60 * 16_000)], into: first)
        for await event in first.events {
            if case .status(let s) = event, s.duration == 60, s.backlog == 0 { break }
        }
        await first.abandon()
        let journal = try String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8)
        let state = readJournal(text: journal)
        #expect((state.checkpoint?.resumeSample ?? 0) > 30 * 16_000)
        #expect(state.segments.count > 1, "\(state.segments.count) segments, resume at \(state.checkpoint?.resumeSample ?? 0)")
        return recording
    }

    @Test func continuesRecordingAfterACrash() async throws {
        let recording = try await crashHalfway()
        let second = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        // Picked up the journaled segments without transcribing them again.
        let kept = await second.transcript().segments.count
        #expect(kept > 1, "\(kept) kept")
        try await record(audio[(60 * 16_000)...], into: second)
        let done = try await second.finish()
        #expect(abs(done.duration - 120) < 0.01)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(text(saved.segments) == text(try await reference(audio)))
    }

    @Test func finishesWhatACrashLeft() async throws {
        let recording = try await crashHalfway()
        let finishing = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .finish)
        let done = try await finishing.finish()
        #expect(abs(done.duration - 60) < 0.01)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(text(saved.segments) == text(try await reference(Array(audio[..<(60 * 16_000)]))))
        #expect(await finishing.stats().liveJobs == 0)
    }

    @Test func skipsLiveTextWhileBehind() async throws {
        let recording = try await store.addRecording(title: "Overleg")
        let engines = Engines(asr: SlowAsrEngine(), vad: FakeVoiceActivityDetector())
        let live = try await LiveRecording.open(recording, store: store, engines: engines, mode: .record)
        try await live.append(Array(audio[..<(60 * 16_000)]))
        _ = try await live.finish()
        let stats = await live.stats()
        #expect(stats.skippedLiveJobs > 0)
        #expect(await live.maxBacklog > 2)
    }

    @Test func appendableFileSurvivesReopening() throws {
        let url = base.appendingPathComponent("a.f32")
        let file = try AppendableAudioFile(url: url)
        try file.append([1, 2, 3])
        #expect(try file.read(1..<10) == [2, 3])
        // A crash in the middle of a write leaves half a sample.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0, 0]))
        try handle.close()
        let again = try AppendableAudioFile(url: url)
        #expect(again.sampleCount == 3)
        try again.append([4])
        #expect(try again.read(0..<4) == [1, 2, 3, 4])
        #expect(LiveRecording.level([]) == 0)
        #expect(LiveRecording.level([Float](repeating: 1, count: 10)) == 1)
    }
}
