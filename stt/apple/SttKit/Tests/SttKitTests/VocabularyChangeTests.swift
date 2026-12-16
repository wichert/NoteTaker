import Foundation
import Testing
@testable import SttKit

/// Word lists that change while a recording or import is transcribed (ADR 0010 section 2).
struct VocabularyChangeTests {
    let base: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitChange-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    var store: RecordingStore { RecordingStore(baseDirectory: base) }
    let audio = syntheticAudio(seconds: 120, seed: 7)
    /// The fake engine writes "woorden." every other word; the fake scores let this term win.
    static let worden = [WordListTerm(text: "worden")]
    /// Needs no scores: every "woord" the fake engine writes becomes "Notulist".
    static let notulist = WordListTerm(text: "Notulist", alternatives: ["woord"])

    /// A change of the word list once `at` seconds are recorded.
    struct Change {
        var at: Int
        var terms: [WordListTerm]
    }

    func words(_ segments: [Segment]) -> [String] { segments.flatMap(\.sentences).flatMap(\.words).map(\.text) }
    func text(_ segments: [Segment]) -> [String] { segments.flatMap { $0.sentences.map(\.text) } }

    /// Feeds `samples` in 100 ms chunks, as the microphone does (but as fast as possible).
    func record(_ samples: ArraySlice<Float>, into live: LiveRecording) async throws {
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + 1_600, samples.endIndex)
            try await live.append(Array(samples[i..<end]))
            i = end
        }
    }

    /// Records `audio` from `from` to `to` seconds and waits until it is transcribed. Before each
    /// change, everything recorded so far is transcribed, so where a change applies from does not
    /// depend on how fast the engines are.
    func play(_ live: LiveRecording, from: Int, to: Int, changes: [Change] = []) async throws {
        var at = from
        for change in changes where change.at >= from && change.at < to {
            try await record(audio[(at * 16_000)..<(change.at * 16_000)], into: live)
            await live.drained()
            await live.setVocabulary(change.terms)
            at = change.at
        }
        try await record(audio[(at * 16_000)..<(to * 16_000)], into: live)
        await live.drained()
    }

    /// The same recording without a crash.
    func uninterrupted(_ changes: [Change]) async throws -> (Recording, Transcript) {
        let recording = try await store.addRecording(title: "Zonder onderbreking")
        let live = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(live, from: 0, to: 120, changes: changes)
        let done = try await live.finish()
        return (done, try #require(try await store.transcript(for: recording.id)))
    }

    func journal(of recording: Recording) throws -> String {
        try String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8)
    }

    @Test func wordsAddedDuringARecordingAreUsedFromThen() async throws {
        let recording = try await store.addRecording(title: "Overleg")
        let live = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(live, from: 0, to: 60, changes: [Change(at: 30, terms: Self.worden)])
        let done = try await live.finish()
        let midway = try #require(done.midway)
        #expect(midway.map(\.text) == ["worden"])
        let from = midway[0].fromSegment
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(try #require(saved.segments.first).id < from)
        let before = words(saved.segments.filter { $0.id < from })
        let after = words(saved.segments.filter { $0.id >= from })
        #expect(before.contains("woorden."))
        #expect(!after.isEmpty && !after.contains("woorden."))
        #expect(after.contains { $0.lowercased() == "worden." })
        // The start list stays until the words are looked for in what came before.
        #expect(done.applied == nil)
        let stored = try #require(await store.all().first { $0.id == recording.id })
        #expect(stored.midway == midway && stored.applied == nil)
    }

    @Test func wordsGivenBeforeAnythingIsSaidAreNotMidway() async throws {
        let recording = try await store.addRecording(title: "Overleg")
        let live = try await LiveRecording.open(
            recording, store: store, engines: .fake, mode: .record, vocabulary: Self.worden)
        try await play(live, from: 0, to: 30)
        let done = try await live.finish()
        #expect(done.midway == nil)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(!words(saved.segments).contains("woorden."))
        #expect(words(saved.segments).contains { $0.lowercased() == "worden." })
    }

    @Test func aChangeSurvivesACrashAfterTheNextCheckpoint() async throws {
        let changes = [Change(at: 30, terms: Self.worden)]
        let (reference, referenceText) = try await uninterrupted(changes)
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(first, from: 0, to: 60, changes: changes)
        #expect(try journal(of: recording).contains(#""vocabulary""#))
        await first.abandon()
        let second = try await LiveRecording.open(
            recording, store: store, engines: .fake, mode: .record, vocabulary: Self.worden)
        try await play(second, from: 60, to: 120, changes: changes)
        let done = try await second.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(text(saved.segments) == text(referenceText.segments))
        #expect(done.midway != nil && done.midway == reference.midway)
    }

    @Test func aChangeLostInACrashIsMadeAgainOnOpen() async throws {
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(first, from: 0, to: 30)
        // Changed, then a crash before the next checkpoint: the journal doesn't have it.
        await first.setVocabulary(Self.worden)
        await first.abandon()
        let journal = try journal(of: recording)
        #expect(!journal.contains(#""vocabulary""#))
        let next = try #require(readJournal(text: journal).checkpoint).nextSegmentId
        let second = try await LiveRecording.open(
            recording, store: store, engines: .fake, mode: .record, vocabulary: Self.worden)
        try await play(second, from: 30, to: 120)
        let done = try await second.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        let before = words(saved.segments.filter { $0.id < next })
        let after = words(saved.segments.filter { $0.id >= next })
        #expect(before.contains("woorden."))
        #expect(!after.isEmpty && !after.contains("woorden."))
        #expect(after.contains { $0.lowercased() == "worden." })
        #expect(try #require(done.midway?.first).fromSegment >= next)
    }

    @Test func theListIsInTheJournalOncePerChange() async throws {
        let changes = [
            Change(at: 30, terms: Self.worden),
            Change(at: 75, terms: Self.worden + [Self.notulist]),
        ]
        let (reference, referenceText) = try await uninterrupted(changes)
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(first, from: 0, to: 100, changes: changes)
        let journal = try journal(of: recording)
        let checkpoints = journal.split(separator: "\n").filter { $0.contains(#""type":"checkpoint""#) }
        let withList = checkpoints.filter { $0.contains(#""vocabulary""#) }
        #expect(withList.count == 2)
        #expect(checkpoints.count > withList.count + 2, "\(checkpoints.count) checkpoints")
        // Reading the journal carries the list forward to the last checkpoint.
        let state = readJournal(text: journal)
        let terms = try #require(state.checkpoint?.vocabulary).map(\.term.text)
        #expect(terms == ["worden", "Notulist"])
        await first.abandon()
        // Resumed from the journal alone: the same as without the crash.
        let second = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await play(second, from: 100, to: 120, changes: changes)
        let done = try await second.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(text(saved.segments) == text(referenceText.segments))
        #expect(words(saved.segments).contains("Notulist"))
        #expect(done.midway?.map(\.text) == ["worden", "Notulist"])
        #expect(done.midway == reference.midway)
    }

    @Test func theSameWordsAgainLeaveTheJournalAsItWas() async throws {
        // The app gives a recording's words on open and with every save, mostly unchanged: in
        // another order, or with the alternatives in another order, they are no change.
        let start = [WordListTerm(text: "Notulist", alternatives: ["woord", "vergadering"])] + Self.worden
        let same = Self.worden + [WordListTerm(text: "Notulist", alternatives: ["vergadering", "woord", "woord"])]
        let recording = try await store.addRecording(title: "Overleg", applied: start)
        let live = try await LiveRecording.open(
            recording, store: store, engines: .fake, mode: .record, vocabulary: same)
        try await play(live, from: 0, to: 60, changes: [Change(at: 30, terms: same)])
        let journal = try journal(of: recording)
        #expect(journal.contains(#""type":"checkpoint""#))
        #expect(!journal.contains(#""vocabulary""#))
        let done = try await live.finish()
        #expect(done.midway == nil && done.applied == start)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(words(saved.segments).contains("Notulist"))
    }

    @Test func aListThatStartsEmptyStillScores() async throws {
        let audio = syntheticAudio(seconds: 30, seed: 3)
        let plain = try SessionHost(asr: FakeAsrEngine())
        _ = try await plain.push(audio)
        _ = try await plain.finish()
        #expect(await plain.stats.scoringJobs == 0)
        let host = try SessionHost(asr: FakeAsrEngine())
        await host.setVocabulary(Self.worden.map(\.term))
        _ = try await host.push(audio)
        _ = try await host.finish()
        #expect(await host.stats.scoringJobs > 0)
        let written = words(await host.transcript().segments)
        #expect(!written.contains("woorden.") && written.contains { $0.lowercased() == "worden." })
        #expect(await host.vocabulary().map(\.term) == Self.worden.map(\.term))
    }

    @Test func scoringJobsAtTheCandidateLimitAreCounted() async throws {
        let engine = CountingAsrEngine()
        let host = try SessionHost(asr: engine)
        // Many words that sound like the fake engine's "woorden": more candidates than an
        // utterance gets.
        let terms = ["worden", "woerden", "woorde", "worde", "woorder", "woordeen", "voorden", "wouden"]
        await host.setVocabulary(terms.map { Term(text: $0, alternatives: []) })
        _ = try await host.push(syntheticAudio(seconds: 60, seed: 3))
        _ = try await host.finish()
        let counts = engine.counts
        let stats = await host.stats
        #expect(stats.scoringJobs == counts.count)
        #expect(stats.scoringCapped == counts.filter { $0 >= Int(wordListMaxCandidates()) }.count)
        #expect(stats.scoringCapped > 0, "candidates per job: \(counts)")
    }

    @Test func anImportTakesWordsGivenWhileItRuns() async throws {
        let audio = syntheticAudio(seconds: 90, seed: 3)
        let wav = base.appendingPathComponent("overleg.wav")
        try writeWav(audio, to: wav)
        let added = try await store.add(copying: wav)
        let feed = VocabularyFeed([])
        // After 60 s of the 90: words given while it runs.
        feed.afterStep = { [weak feed] step in if step == 1 { feed?.set(Self.worden) } }
        for try await _ in RecordingImport.run(added, store: store, engines: .fake, vocabulary: feed) {}
        let stored = try #require(await store.all().first { $0.id == added.id })
        let midway = try #require(stored.midway)
        #expect(midway.map(\.text) == ["worden"])
        #expect(feed.midway == midway)
        #expect(stored.applied == nil)
        let from = midway[0].fromSegment
        let saved = try #require(try await store.transcript(for: added.id))
        let before = words(saved.segments.filter { $0.id < from })
        let after = words(saved.segments.filter { $0.id >= from })
        #expect(before.contains("woorden."))
        #expect(!after.isEmpty && !after.contains("woorden."))
        #expect(after.contains { $0.lowercased() == "worden." })
    }

    @Test func wordsGivenAfterTheLastStepReachTheLastUtterance() async throws {
        let audio = syntheticAudio(seconds: 90, seed: 3)
        let wav = base.appendingPathComponent("overleg.wav")
        try writeWav(audio, to: wav)
        let added = try await store.add(copying: wav)
        let feed = VocabularyFeed([])
        // 90 s are 3 steps: after the last one, before the end.
        feed.afterStep = { [weak feed] step in if step == 2 { feed?.set(Self.worden) } }
        for try await _ in RecordingImport.run(added, store: store, engines: .fake, vocabulary: feed) {}
        let stored = try #require(await store.all().first { $0.id == added.id })
        let from = try #require(stored.midway?.first).fromSegment
        let saved = try #require(try await store.transcript(for: added.id))
        let after = words(saved.segments.filter { $0.id >= from })
        #expect(words(saved.segments.filter { $0.id < from }).contains("woorden."))
        #expect(!after.isEmpty && !after.contains("woorden."))
        #expect(after.contains { $0.lowercased() == "worden." })
    }

    @Test func anImportStartsWithTheWordsOfItsFeed() async throws {
        let wav = base.appendingPathComponent("overleg.wav")
        try writeWav(syntheticAudio(seconds: 30, seed: 3), to: wav)
        let added = try await store.add(copying: wav, applied: [Self.notulist])
        let feed = VocabularyFeed(Self.worden)
        for try await _ in RecordingImport.run(added, store: store, engines: .fake, vocabulary: feed) {}
        let stored = try #require(await store.all().first { $0.id == added.id })
        // An import starts from scratch: its applied words are the feed's.
        #expect(stored.applied == Self.worden)
        #expect(stored.midway == nil)
        let saved = try #require(try await store.transcript(for: added.id))
        #expect(!words(saved.segments).contains("woorden."))
        #expect(!words(saved.segments).contains("Notulist"))
    }
}

/// The fake engine, noting how many candidates each scoring job has.
final class CountingAsrEngine: AsrEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [Int] = []
    var counts: [Int] { lock.withLock { seen } }

    func transcribe(_ samples: [Float]) async throws -> AsrResult { fakeAsr(numSamples: UInt64(samples.count)) }

    var tokenPieces: [String] { fakePieces() }

    func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] {
        lock.withLock { seen.append(job.candidates.count) }
        return job.candidates.map { fakeScores(candidate: $0, preferWritten: false) }
    }
}
