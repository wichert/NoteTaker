import Foundation
import Testing
@testable import SttKit

/// Speakers with the fake engines on synthetic conversations, whose voices differ in loudness.
struct SpeakerTests {
    let base: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitSpeakers-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    var store: RecordingStore { RecordingStore(baseDirectory: base) }

    /// Share of sentence time whose speaker matches the truth, each label counted as the true
    /// speaker it is most often.
    func agreement(_ t: Transcript, _ truth: [SpeakerTurn]) -> Double {
        var counts: [UInt32: [UInt32: Double]] = [:]
        var total = 0.0
        for s in t.segments.flatMap(\.sentences) {
            let mid = (s.start + s.end) / 2
            guard let label = s.speaker, let real = truth.first(where: { $0.start <= mid && mid < $0.end })?.speaker
            else { continue }
            counts[label, default: [:]][real, default: 0] += s.end - s.start
            total += s.end - s.start
        }
        let hits = counts.values.map { $0.values.max() ?? 0 }.reduce(0, +)
        return total > 0 ? hits / total : 0
    }

    func record(_ samples: ArraySlice<Float>, into live: LiveRecording) async throws {
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + 1_600, samples.endIndex)
            try await live.append(Array(samples[i..<end]))
            i = end
        }
    }

    @Test func importTellsSpeakersApart() async throws {
        let conversation = syntheticConversation(seconds: 180, seed: 3, speakers: 3)
        var transcript: Transcript?
        var updated = false
        for try await event in FileTranscription.transcribe(
            InMemoryAudio(conversation.audio), asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector(),
            speakers: FakeSpeakerEngine()) {
            switch event {
            case .finished(let t, let stats):
                transcript = t
                #expect(stats.embedJobs == 0) // no live labels for an import
            case .transcript(.speakersUpdated): updated = true
            default: break
            }
        }
        let t = try #require(transcript)
        #expect(updated)
        #expect(t.speakers.map(\.id) == [1, 2, 3])
        #expect(t.segments.flatMap(\.sentences).allSatisfy { $0.speaker != nil })
        #expect(agreement(t, conversation.turns) > 0.9)
    }

    @Test func importWithoutASpeakerEngineHasNoSpeakers() async throws {
        let conversation = syntheticConversation(seconds: 60, seed: 3, speakers: 2)
        for try await event in FileTranscription.transcribe(
            InMemoryAudio(conversation.audio), asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector()) {
            if case .finished(let t, _) = event {
                #expect(t.speakers.isEmpty)
                #expect(!t.segments.isEmpty)
            }
        }
    }

    @Test func recordingLabelsSpeakersLiveAndNumbersThemInOrder() async throws {
        let conversation = syntheticConversation(seconds: 150, seed: 11, speakers: 4)
        let recording = try await store.addRecording(title: "Overleg")
        let live = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        let collector = Task {
            var finals: [Segment] = []
            var speakerProgress = false
            for await event in live.events {
                switch event {
                case .transcript(.finalized(let s)): finals.append(s)
                case .speakers: speakerProgress = true
                default: break
                }
            }
            return (finals, speakerProgress)
        }
        try await record(conversation.audio[...], into: live)
        _ = try await live.finish()
        let (finals, speakerProgress) = await collector.value
        #expect(speakerProgress)
        // Every utterance arrived with a speaker while recording.
        #expect(!finals.isEmpty)
        #expect(finals.flatMap(\.sentences).allSatisfy { $0.speaker != nil })
        let liveTranscript = Transcript(
            schemaVersion: 2, duration: 150, segments: finals, speakers: [])
        #expect(agreement(liveTranscript, conversation.turns) > 0.85)

        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(saved.speakers.count == 4)
        #expect(agreement(saved, conversation.turns) > 0.9)
        // Each live label became one final speaker (the numbers follow who speaks first).
        func labels(_ segments: [Segment]) -> [UInt32?] {
            segments.flatMap { $0.sentences.flatMap { s in s.words.map { _ in s.speaker } } }
        }
        let (a, b) = (labels(finals.sorted { $0.id < $1.id }), labels(saved.segments))
        #expect(a.count == b.count)
        var pairs: [String: Int] = [:]
        for (x, y) in zip(a, b) { pairs["\(String(describing: x))>\(String(describing: y))", default: 0] += 1 }
        let best = Dictionary(grouping: pairs, by: { $0.key.split(separator: ">")[0] })
            .mapValues { $0.map(\.value).max() ?? 0 }
        let same = best.values.reduce(0, +)
        #expect(Double(same) / Double(max(a.count, 1)) > 0.85, "\(same) of \(a.count)")
        // Down the page, the speakers come in as 1, 2, 3, 4.
        var seen: [UInt32] = []
        for id in b.compactMap({ $0 }) where !seen.contains(id) { seen.append(id) }
        #expect(seen == [1, 2, 3, 4])
    }

    @Test func speakersSurviveACrash() async throws {
        let conversation = syntheticConversation(seconds: 120, seed: 5, speakers: 3)
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await record(conversation.audio[..<(60 * 16_000)], into: first)
        for await event in first.events {
            if case .status(let s) = event, s.duration == 60, s.backlog == 0 { break }
        }
        await first.abandon()
        let journal = readJournal(text: try String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8))
        #expect(journal.checkpoint?.speakers.isEmpty == false)
        #expect(journal.segments.flatMap(\.sentences).allSatisfy { $0.speaker != nil })

        let second = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await record(conversation.audio[(60 * 16_000)...], into: second)
        _ = try await second.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(saved.speakers.count == 3)
        #expect(agreement(saved, conversation.turns) > 0.9)
    }
}
