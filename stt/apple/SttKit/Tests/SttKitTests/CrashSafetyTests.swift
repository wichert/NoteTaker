import Foundation
import Testing
@testable import SttKit

/// What is left after a crash, a power cut or a full disk can always be continued or finished,
/// and nothing that cannot be read is lost (docs/release/crash-safety.md).
struct CrashSafetyTests {
    let live = LiveRecordingTests()
    var store: RecordingStore { live.store }
    var audio: [Float] { live.audio }

    @Test func aTornJournalLineLosesNothingAfterIt() async throws {
        let recording = try await live.crashHalfway()
        let url = store.journalURL(for: recording.id)
        let before = readJournal(text: try String(contentsOf: url, encoding: .utf8))
        // The crash cut the last line short.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"type":"segment","segment":{"id":99,"st"#.utf8))
        try handle.close()

        let second = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        #expect(await second.transcript().segments.count == before.segments.count)
        try await live.record(audio[(60 * 16_000)..<(90 * 16_000)], into: second)
        for await event in second.events {
            if case .status(let s) = event, s.duration == 90, s.backlog == 0 { break }
        }
        await second.abandon()
        // The lines written after the torn one are all there.
        let after = readJournal(text: try String(contentsOf: url, encoding: .utf8))
        #expect(after.segments.count > before.segments.count)
        #expect((after.checkpoint?.resumeSample ?? 0) > (before.checkpoint?.resumeSample ?? 0))

        let finishing = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .finish)
        _ = try await finishing.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(live.text(saved.segments) == live.text(try await live.reference(Array(audio[..<(90 * 16_000)]))))
    }

    @Test func aCheckpointPastTheAudioStartsOver() async throws {
        // A power cut before the last audio reached the disk (older builds did not sync it).
        let recording = try await live.crashHalfway()
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).truncate(to: 20 * 16_000)
        let finishing = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .finish)
        let done = try await finishing.finish()
        #expect(abs(done.duration - 20) < 0.01)
        let saved = try #require(try await store.transcript(for: recording.id))
        #expect(live.text(saved.segments) == live.text(try await live.reference(Array(audio[..<(20 * 16_000)]))))
    }

    @Test func aFullDiskStopsTheRecordingAndKeepsIt() async throws {
        let free = Locked<Int64>(10_000_000_000)
        let space = DiskSpace { _ in free.value }
        let recording = try await store.addRecording(title: "Overleg")
        let session = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record, space: space)
        try await live.record(audio[..<(45 * 16_000)], into: session)
        free.mutate { $0 = 50_000_000 }
        // Checked once a minute of audio: the recording stops at the next check.
        await #expect(throws: RecordingError.diskFull) {
            try await live.record(audio[(45 * 16_000)...], into: session)
        }
        let done = try await session.finish()
        #expect(done.state == .ready)
        #expect(abs(done.duration - 60) < 0.2)
        #expect(space.level(at: base) == .full)
        free.mutate { $0 = 300_000_000 }
        #expect(space.level(at: base) == .low)
        #expect(DiskSpace.fixed(2_000_000_000).level(at: base) == .enough)
        #expect(DiskSpace { _ in nil }.level(at: base) == .enough)
        #expect(DiskSpace.system.available(base.appendingPathComponent("not/there/yet")) != nil)
    }

    @Test func anEncodeStoppedByACrashLeavesNothingBehind() async throws {
        let recording = try await live.crashHalfway()
        // A crash during the encode at the end left its temporary file.
        let left = store.folder(for: recording.id).appendingPathComponent(".\(UUID().uuidString).m4a")
        try Data(count: 1_000).write(to: left)
        let finishing = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .finish)
        _ = try await finishing.finish()
        let files = try FileManager.default.contentsOfDirectory(atPath: store.folder(for: recording.id).path)
        #expect(files.sorted() == ["audio-16k.f32", "audio.m4a", "recording.json", "transcript.json"])
    }

    @Test func aResumedRecordingHearsSpeechAsAnUninterruptedOneDoes() async throws {
        // A detector with memory, like Silero: started afresh at the checkpoint, it would hear
        // the next utterance start later than the uninterrupted recording did.
        let engines = Engines(asr: FakeAsrEngine(), vad: WarmingUpVoiceActivityDetector())
        let whole = try await store.addRecording(title: "Heel")
        let uninterrupted = try await LiveRecording.open(whole, store: store, engines: engines, mode: .record)
        try await live.record(live.audio[...], into: uninterrupted)
        _ = try await uninterrupted.finish()
        let reference = try #require(try await store.transcript(for: whole.id))

        let recording = try await live.crashHalfway(engines: engines)
        let journal = try String(contentsOf: store.journalURL(for: recording.id), encoding: .utf8)
        let checkpoint = try #require(readJournal(text: journal).checkpoint)
        let kept = LiveRecording.detectorState(in: journal, at: checkpoint)
        #expect(kept != nil)
        let second = try await LiveRecording.open(recording, store: store, engines: engines, mode: .record)
        try await live.record(live.audio[(60 * 16_000)...], into: second)
        _ = try await second.finish()
        let resumed = try #require(try await store.transcript(for: recording.id))
        #expect(resumed.segments.map(\.start) == reference.segments.map(\.start))
        #expect(live.text(resumed.segments) == live.text(reference.segments))
    }

    @Test func aRecordingInterruptedInTheMiddleOfSpeechIsFinishedTheSame() async throws {
        // People who don't pause: utterances are cut in the middle of speech, and a checkpoint
        // there has the detector's state and the cut utterance with it (crash-safety.md, 14).
        let engines = Engines(asr: FakeAsrEngine(), vad: RememberingVoiceActivityDetector())
        let speech = Self.speechWithoutPauses(seconds: 110)
        let recording = try await store.addRecording(title: "Overleg")
        let first = try await LiveRecording.open(recording, store: store, engines: engines, mode: .record)
        for start in stride(from: 0, to: speech.count, by: 16_000) {
            try await first.append(Array(speech[start..<min(start + 16_000, speech.count)]))
            await first.drained()
        }
        await first.abandon()
        let url = store.journalURL(for: recording.id)
        let journal = try String(contentsOf: url, encoding: .utf8)
        let interrupted = try #require(try await store.all().first)

        // Killed after each checkpoint in turn, then finished; the first is the reference.
        var lines: [Substring] = []
        var texts: [[String]] = []
        var starts: [[Double]] = []
        for line in journal.split(separator: "\n") {
            lines.append(line)
            guard line.contains(#""type":"checkpoint""#) else { continue }
            let left = lines.joined(separator: "\n") + "\n"
            let checkpoint = try #require(readJournal(text: left).checkpoint)
            #expect(
                LiveRecording.detectorState(in: left, at: checkpoint) != nil,
                "no detector state at \(checkpoint.resumeSample)")
            try await store.save(interrupted)
            try Data(left.utf8).write(to: url)
            let finishing = try await LiveRecording.open(interrupted, store: store, engines: engines, mode: .finish)
            _ = try await finishing.finish()
            let saved = try #require(try await store.transcript(for: recording.id))
            texts.append(live.text(saved.segments))
            starts.append(saved.segments.map(\.start))
        }
        #expect(texts.count >= 4, "\(texts.count) checkpoints")
        let whole = try await store.addRecording(title: "Heel")
        let uninterrupted = try await LiveRecording.open(whole, store: store, engines: engines, mode: .finish)
        try await uninterrupted.append(speech)
        _ = try await uninterrupted.finish()
        let reference = try #require(try await store.transcript(for: whole.id))
        #expect(zip(reference.segments, reference.segments.dropFirst()).contains { $0.end == $1.start })
        for (text, start) in zip(texts, starts) {
            #expect(start == reference.segments.map(\.start))
            #expect(text == live.text(reference.segments))
        }
    }

    /// Loud and less loud, a quarter of a second each, with a short dip now and then.
    static func speechWithoutPauses(seconds: Int) -> [Float] {
        var random = UInt32(7)
        var samples: [Float] = []
        while samples.count < seconds * 16_000 {
            random = random &* 1_664_525 &+ 1_013_904_223
            let value = Float(random >> 16) / 65_536
            let amplitude: Float = value < 0.15 ? 0.01 : 0.3 + 0.4 * value
            samples += (0..<4_000).map { amplitude * sin(Float($0) * 0.07) }
        }
        return samples
    }

    @Test func diskFullErrorsAreRecognized() {
        #expect(RecordingError.diskFull.isDiskFull)
        #expect(CocoaError(.fileWriteOutOfSpace).isDiskFull)
        #expect(POSIXError(.ENOSPC).isDiskFull)
        #expect(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)).isDiskFull)
        #expect(!CocoaError(.fileNoSuchFile).isDiskFull)
    }

    @Test func onlyOneAppUsesALibrary() throws {
        var first = LibraryLock.acquire(store)
        #expect(first != nil)
        #expect(LibraryLock.acquire(store) == nil)
        first = nil
        #expect(LibraryLock.acquire(store) != nil)
    }

    @Test func aDamagedRecordingStaysInTheLibrary() async throws {
        let good = try await store.addRecording(title: "Overleg")
        let bad = try await store.addRecording(title: "Kapot")
        try Data("{ niet af".utf8).write(to: store.metadataURL(for: bad.id))
        let all = await store.all()
        #expect(all.count == 2)
        let damaged = try #require(all.first { $0.id == bad.id })
        #expect(damaged.isDamaged == true && damaged.state == .failed)
        #expect(all.first { $0.id == good.id }?.isDamaged == nil)
        // Saving the stand-in never replaces the file; deleting it moves the folder to the Trash.
        try await store.save(damaged)
        #expect(try Data(contentsOf: store.metadataURL(for: bad.id)) == Data("{ niet af".utf8))
        try await store.delete(bad.id)
        #expect(await store.all().map(\.id) == [good.id])
        // A good recording never writes the key.
        let json = try String(contentsOf: store.metadataURL(for: good.id), encoding: .utf8)
        #expect(!json.contains("isDamaged"))
    }

    @Test func anUnfinishedImportFolderIsRemoved() async throws {
        let id = UUID()
        let folder = store.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 1_000).write(to: folder.appendingPathComponent("audio.wav"))
        let empty = store.folder(for: UUID())
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        // A folder with more in it than a partial copy is kept, as damaged.
        let kept = UUID()
        try FileManager.default.createDirectory(at: store.folder(for: kept), withIntermediateDirectories: true)
        try Data(count: 400).write(to: store.analysisURL(for: kept))
        let all = await store.all()
        #expect(all.map(\.id) == [kept])
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: empty.path))
    }

    @Test func damagedWordListsAreKeptAside() async throws {
        try await store.saveWordLists([WordList(title: "Team", terms: [WordListTerm(text: "Kees")])])
        let url = store.wordListsURL
        try Data("[{ niet af".utf8).write(to: url)
        #expect(await store.wordLists().isEmpty)
        let aside = url.deletingLastPathComponent().appendingPathComponent("word-lists.damaged.json")
        #expect(try Data(contentsOf: aside) == Data("[{ niet af".utf8))
        try await store.saveWordLists([])
        #expect(try Data(contentsOf: aside) == Data("[{ niet af".utf8))
    }

    @Test func damagedContextsAreKeptAside() async throws {
        try await store.saveContexts([RecordingContext(name: "Team", terms: [WordListTerm(text: "Kees")])])
        let url = store.contextsURL
        try Data(#"{"contexts": [{ niet af"#.utf8).write(to: url)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen"] && contexts[0].terms.isEmpty)
        let aside = url.deletingLastPathComponent().appendingPathComponent("contexts.damaged.json")
        #expect(try Data(contentsOf: aside) == Data(#"{"contexts": [{ niet af"#.utf8))
        try await store.saveContexts(contexts)
        #expect(try await store.contexts(defaultName: "Algemeen") == contexts)
        #expect(try Data(contentsOf: aside) == Data(#"{"contexts": [{ niet af"#.utf8))
    }

    var base: URL { store.root }
}

/// Like the fake detector, but hears nothing in a new stream's first three frames: a detector with
/// memory, whose answers after a fresh start differ from those of one that went on.
struct WarmingUpVoiceActivityDetector: VoiceActivityDetector {
    func makeStream() async -> any VadStream { Stream(seen: 0) }
    func makeStream(restoring state: [Float]) async -> any VadStream { Stream(seen: Int(state.first ?? 0)) }

    actor Stream: VadStream {
        var seen: Int
        init(seen: Int) { self.seen = seen }

        func probabilities(_ frames: [[Float]]) async throws -> [Float] {
            let heard = try await FakeVoiceActivityDetector().makeStream().probabilities(frames)
            return heard.map { p in
                seen += 1
                return seen > 3 ? p : 0.05
            }
        }

        func state() async -> [Float]? { [Float(seen)] }
    }
}

/// A detector whose every answer depends on all it heard before, and on how the audio is cut into
/// frames, like Silero.
struct RememberingVoiceActivityDetector: VoiceActivityDetector {
    func makeStream() async -> any VadStream { Stream(memory: 0) }
    func makeStream(restoring state: [Float]) async -> any VadStream { Stream(memory: state[0]) }

    actor Stream: VadStream {
        var memory: Float
        init(memory: Float) { self.memory = memory }

        func probabilities(_ frames: [[Float]]) async throws -> [Float] {
            frames.map { frame in
                let energy = frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))
                memory = 0.4 * memory + 0.6 * min(energy.squareRoot() * 2.5, 1)
                return memory
            }
        }

        func state() async -> [Float]? { [memory] }
    }
}
