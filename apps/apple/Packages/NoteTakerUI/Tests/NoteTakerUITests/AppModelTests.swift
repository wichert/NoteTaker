import AVFoundation
import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

@MainActor
struct AppModelTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUITests-\(UUID().uuidString)")

    /// `seconds` of tone and silence, alternating per second, as a 48 kHz WAV.
    func wav(_ name: String, seconds: Int) throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let n = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for i in 0..<Int(n) {
            buffer.floatChannelData![0][i] = (i / 48_000) % 2 == 1 ? 0.3 * sin(Float(i) * 0.06) : 0
        }
        try file.write(from: buffer)
        return url
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    @Test func importsRenamesAndDeletes() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await model.start()
        #expect(model.setup == .ready)

        let ids = await model.importFiles([try wav("Overleg.wav", seconds: 8)])
        let id = try #require(ids.first)
        #expect(model.recording(id)?.title == "Overleg")
        // Ready comes with the import's last event; its progress is cleared just after.
        try await waitUntil {
            model.recording(id)?.state == .ready && model.importProgress[id] == nil && model.queue.isEmpty
        }
        let transcript = try #require(await model.transcript(for: id))
        #expect(!transcript.segments.isEmpty)

        model.rename(id, to: "  Projectoverleg  ")
        model.rename(id, to: "   ") // an empty name is not taken
        #expect(model.recording(id)?.title == "Projectoverleg")
        await model.saved()
        let reloaded = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await reloaded.start()
        #expect(reloaded.recordings.map(\.title) == ["Projectoverleg"])

        await model.delete(id)
        #expect(model.recordings.isEmpty)
        #expect(await RecordingStore(baseDirectory: base).all().isEmpty)
    }

    @Test func resumesAnImportThatWasInterrupted() async throws {
        let store = RecordingStore(baseDirectory: base)
        let added = try await store.add(copying: try wav("half.wav", seconds: 4)) // never transcribed
        let model = AppModel(store: store, models: .fake)
        await model.start()
        try await waitUntil { model.recording(added.id)?.state == .ready }
    }

    @Test func setupIsNeededWithoutModels() async throws {
        let models = ModelProvider(isDownloaded: { false }, load: { _ in .fake })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        await model.start()
        #expect(model.setup == .needed)
        model.downloadModels()
        try await waitUntil { model.setup == .ready }
    }

    @Test func aFileOpenedWhileTheAppStartsGoesIntoTheContextUsedLast() async throws {
        let defaults = UserDefaults(suiteName: "NoteTakerUIOpen-\(UUID().uuidString)")!
        let before = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, defaults: defaults)
        await before.start()
        let zuidrand = before.newContext()
        before.setLanguage(.en, of: zuidrand)
        defaults.set(zuidrand.uuidString, forKey: AppModel.lastContextKey)
        await before.saved()

        // Opened before the library is read: the contexts are not known yet.
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, defaults: defaults)
        await model.open([try wav("Gedeeld.wav", seconds: 4)])
        #expect(model.recordings.isEmpty)
        await model.start()
        let opened = try #require(model.recordings.first)
        #expect(opened.title == "Gedeeld" && opened.contextId == zuidrand && opened.language == .en)
        #expect(model.selection == opened.id)
        try await waitUntil { model.recording(opened.id)?.state == .ready }
        // Opened later: imported at once.
        await model.open([try wav("Later.wav", seconds: 4)])
        #expect(model.recordings.map(\.title).contains("Later"))
    }

    @Test func aFileOpenedBeforeSetupWaitsForTheModels() async throws {
        let downloads = FakeDownloads()
        let models = ModelProvider(isDownloaded: { downloads.done }, load: { _ in downloads.load() })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        await model.start()
        #expect(model.setup == .needed)
        await model.open([try wav("Gedeeld.wav", seconds: 4)])
        let id = try #require(model.recordings.first?.id)
        // Its import gives up at once, without downloading behind the setup screen.
        try await waitUntil { model.queue.isEmpty }
        #expect(downloads.loads == 0 && model.recording(id)?.state == .importing && model.setup == .needed)

        model.downloadModels()
        try await waitUntil { model.setup == .ready && model.recording(id)?.state == .ready }
        #expect(downloads.loads == 1)
    }

    @Test func afterSetupAFailedLoadIsTriedAgain() async throws {
        // Downloaded at start, then gone (FluidAudio removes models it cannot load or that are
        // out of date) and the download failed: the next import downloads them again.
        let attempts = FakeDownloads()
        let models = ModelProvider(isDownloaded: { attempts.loads == 0 }, load: { _ in
            if attempts.attempt() == 1 { throw URLError(.notConnectedToInternet) }
            return .fake
        })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        await model.start()
        #expect(model.setup == .ready)
        try await waitUntil { attempts.loads == 1 }
        let id = try #require(await model.importFiles([try wav("Later.wav", seconds: 4)]).first)
        try await waitUntil { model.recording(id)?.state == .ready }
        #expect(attempts.loads == 2)
    }

    @Test func anImportThatWaitsForALoadThatFailsLoadsAgain() async throws {
        let attempts = FakeDownloads(), gate = Gate()
        let models = ModelProvider(isDownloaded: { true }, load: { _ in
            guard attempts.attempt() == 1 else { return .fake }
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        await model.start()
        let id = try #require(await model.importFiles([try wav("Vroeg.wav", seconds: 4)]).first)
        // Its job has started: the engines are what it waits for next.
        try await waitUntil { work.events == ["start 0"] }
        gate.open()
        try await waitUntil { model.recording(id)?.state == .ready }
        #expect(attempts.loads == 2)
    }

    @Test func aFileOpenedWithTheAppIsShownInsteadOfAnInterruptedRecording() async throws {
        let defaults = UserDefaults(suiteName: "NoteTakerUIOpen-\(UUID().uuidString)")!
        let store = RecordingStore(baseDirectory: base)
        let before = AppModel(store: store, models: .fake, defaults: defaults)
        await before.start()
        let a = before.contexts[0].id
        let b = before.newContext()
        await before.saved()
        // Interrupted in A; B used last.
        let interrupted = try await store.add(copying: try wav("Onderbroken.wav", seconds: 4), context: a)
        _ = try await store.update(interrupted.id) { $0.state = .recording }
        defaults.set(b.uuidString, forKey: AppModel.lastContextKey)

        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, defaults: defaults)
        await model.open([try wav("Gedeeld.wav", seconds: 4)])
        await model.start()
        let opened = try #require(model.recordings.first { $0.title == "Gedeeld" })
        #expect(opened.contextId == b && model.selection == opened.id)
        try await waitUntil { model.recording(opened.id)?.state == .ready }
    }

    #if os(iOS)
    @Test func theInboxCopyOfAnOpenedFileIsRemoved() async throws {
        let inbox = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let copy = inbox.appendingPathComponent("Gedeeld-\(UUID().uuidString).wav")
        try FileManager.default.moveItem(at: try wav("Gedeeld.wav", seconds: 4), to: copy)
        let elsewhere = try wav("Elders.wav", seconds: 4)
        #expect(AppModel.isInbox(copy) && !AppModel.isInbox(elsewhere))
        #expect(AppModel.isInbox(URL.temporaryDirectory.appendingPathComponent("biz.simplon.notetaker-Inbox/a.m4a")))
        #expect(!AppModel.isInbox(URL(filePath: "/private/var/mobile/Inbox/a.m4a")))

        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await model.start()
        await model.open([copy, elsewhere])
        #expect(model.recordings.count == 2)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(FileManager.default.fileExists(atPath: elsewhere.path)) // not ours to delete
        try await waitUntil { model.recordings.allSatisfy { $0.state == .ready } }
    }
    #endif

    @Test func formatting() {
        #expect(Formatting.clock(3845) == "1:04:05")
        #expect(Formatting.clock(65) == "1:05")
    }
}

@MainActor
struct RecordingTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIRec-\(UUID().uuidString)")
    let speech = syntheticAudio(seconds: 30, seed: 3)

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    func model(_ input: AudioInput) async -> AppModel {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        await model.start()
        return model
    }

    @Test func recordsShowsLiveTextAndStops() async throws {
        let model = await model(.fake(speech))
        await model.startRecording(now: Date(timeIntervalSince1970: 1_800_000_000))
        let id = try #require(model.active?.id)
        #expect(model.selection == id)
        #expect(model.recording(id)?.state == .recording)
        // "Opname 15 jan. 09:00" (or English): named after when it was made.
        #expect(model.recording(id)?.title.contains("15") == true)
        #expect(!model.canRecord)
        try await waitUntil { (model.active?.status.duration ?? 0) >= 30 }
        try await waitUntil { model.active?.orderedSegments.isEmpty == false }

        await model.stopRecording()
        #expect(model.active == nil)
        let done = try #require(model.recording(id))
        #expect(done.state == .ready)
        #expect(abs(done.duration - 30) < 0.2)
        #expect(done.wordCount > 0)
        let transcript = try #require(await model.transcript(for: id))
        #expect(transcript.segments.allSatisfy { $0.status == .final })
        #expect(FileManager.default.fileExists(atPath: model.audioURL(for: done).path))
    }

    @Test func aRecordingRenamedWhileRecordingKeepsItsName() async throws {
        let model = await model(.fake(speech, speed: 20))
        await model.startRecording()
        let id = try #require(model.active?.id)
        let first = try #require(model.recording(id)?.title)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        model.rename(id, to: "Weekoverleg", undo: undo)
        undo.endUndoGrouping()
        try await waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
        #expect(model.recording(id)?.title == "Weekoverleg")
        await model.saved()
        #expect(await model.store.all().first { $0.id == id }?.title == "Weekoverleg")

        undo.undo()
        #expect(model.recording(id)?.title == first)
        await model.saved()
        let stored = try #require(await model.store.all().first { $0.id == id })
        #expect(stored.title == first && stored.state == .ready)
    }

    @Test func pauseRecordsNothing() async throws {
        // The fake delivers by the clock, however far behind the test is: with sound that ends, a
        // busy machine could have had all of it before the pause, and nothing after.
        let model = await model(.fake(speech, speed: 5, repeats: true))
        await model.startRecording()
        try await waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        model.pauseRecording()
        #expect(model.active?.isPaused == true)
        // Sound captured before the pause is still being processed: all of that, and nothing after.
        let background = BackgroundTests()
        let paused = try await background.standsStill(model)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await background.standsStill(model) == paused)
        model.resumeRecording()
        try await waitUntil { (model.active?.status.duration ?? 0) > paused + 2 }
        await model.stopRecording()
    }

    @Test func aRefusedMicrophoneExplainsWhere() async throws {
        let model = await model(.fake(speech, permitted: false))
        await model.startRecording()
        #expect(model.microphoneDenied)
        #expect(model.active == nil && model.recordings.isEmpty)
    }

    /// A recording left behind by a crash: 20 s of audio on disk, no journal yet.
    func interrupted() async throws -> Recording {
        let store = RecordingStore(baseDirectory: base)
        let recording = try await store.addRecording(title: "Onderbroken")
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).append(Array(speech[..<(20 * 16_000)]))
        return recording
    }

    @Test func offersAnInterruptedRecordingAndFinishesIt() async throws {
        let recording = try await interrupted()
        let model = await model(.fake(speech))
        #expect(model.selection == recording.id)
        #expect(model.isInterrupted(try #require(model.recording(recording.id))))
        model.finishInterrupted(recording.id)
        try await waitUntil { model.recording(recording.id)?.state == .ready }
        #expect(abs((model.recording(recording.id)?.duration ?? 0) - 20) < 0.01)
    }

    @Test func continuesAnInterruptedRecording() async throws {
        let recording = try await interrupted()
        let model = await model(.fake(Array(speech[..<(10 * 16_000)])))
        await model.continueRecording(recording.id)
        #expect(model.active?.id == recording.id)
        try await waitUntil { (model.active?.status.duration ?? 0) >= 30 }
        await model.stopRecording()
        #expect(abs((model.recording(recording.id)?.duration ?? 0) - 30) < 0.2)
        #expect(model.recording(recording.id)?.state == .ready)
    }

    /// Plays `speech` like `.fake`, and counts which kind of capture was asked for.
    final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func add(_ kind: String) { lock.withLock { counts[kind, default: 0] += 1 } }
        func count(_ kind: String) -> Int { lock.withLock { counts[kind] ?? 0 } }
    }

    func counting(_ asked: Asked, _ samples: [Float]) -> AudioInput {
        AudioInput(
            permission: { .granted }, requestPermission: { true },
            makeCapture: { asked.add("microphone"); return FakeAudioCapture(samples: samples) },
            makeMeetingCapture: {
                asked.add("meeting")
                return MeetingCapture(microphone: FakeAudioCapture(samples: samples), system: FakeAudioCapture(samples: []))
            })
    }

    @Test func recordsAMeeting() async throws {
        let asked = Asked()
        let model = await model(counting(asked, speech))
        await model.startRecording(meeting: true, now: Date(timeIntervalSince1970: 1_800_000_000))
        let id = try #require(model.active?.id)
        #expect(model.active?.isMeeting == true)
        #expect(model.recording(id)?.source == .meeting)
        // "Vergadering 15 jan. 09:00" (or English).
        #expect(model.recording(id)?.title.contains("15") == true)
        #expect(model.recording(id)?.title.hasPrefix("Opname") == false)
        #expect(asked.count("meeting") == 1 && asked.count("microphone") == 0)
        try await waitUntil { (model.active?.status.duration ?? 0) >= 30 }
        // The Mac stayed silent the whole time: the screen says so.
        #expect(model.active?.macSoundHeard == false)
        #expect(model.active?.hearsNothingFromTheMac == true)
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
        #expect(model.recording(id)?.wordCount ?? 0 > 0)
    }

    @Test func aPlainRecordingIsNoMeeting() async throws {
        let asked = Asked()
        let model = await model(counting(asked, speech))
        await model.startRecording()
        #expect(model.active?.isMeeting == false)
        #expect(model.active?.hearsNothingFromTheMac == false)
        #expect(asked.count("microphone") == 1 && asked.count("meeting") == 0)
        await model.stopRecording()
    }

    @Test func continuesAnInterruptedMeetingAsAMeeting() async throws {
        let store = RecordingStore(baseDirectory: base)
        let recording = try await store.addRecording(title: "Overleg", source: .meeting)
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).append(Array(speech[..<(5 * 16_000)]))
        let asked = Asked()
        let model = await model(counting(asked, Array(speech[..<(5 * 16_000)])))
        await model.continueRecording(recording.id)
        #expect(model.active?.isMeeting == true)
        #expect(asked.count("meeting") == 1)
        await model.stopRecording()
    }
}

@MainActor
struct SpeakerTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUISpk-\(UUID().uuidString)")

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    /// Records a synthetic three-person conversation and returns the finished recording's id.
    func recorded() async throws -> (AppModel, UUID) {
        let conversation = syntheticConversation(seconds: 60, seed: 3, speakers: 3)
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: .fake(conversation.audio))
        await model.start()
        await model.startRecording()
        let id = try #require(model.active?.id)
        try await waitUntil { (model.active?.status.duration ?? 0) >= 60 }
        // Live labels arrive with the final text.
        try await waitUntil {
            model.active?.orderedSegments.contains { $0.sentences.contains { $0.speaker != nil } } == true
        }
        await model.stopRecording()
        return (model, id)
    }

    func speakers(_ model: AppModel, _ id: UUID) -> [UInt32] { model.transcripts[id]?.speakers.map(\.id) ?? [] }

    /// An undo manager outside an event loop: each change is its own undo step.
    func undoManager() -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return undo
    }

    func step(_ undo: UndoManager, _ change: () async -> Void) async {
        undo.beginUndoGrouping()
        await change()
        undo.endUndoGrouping()
    }

    @Test func aRecordingHasSpeakersThatCanBeNamed() async throws {
        let (model, id) = try await recorded()
        let t = try #require(await model.transcript(for: id))
        #expect(t.speakers.map(\.id) == [1, 2, 3])
        #expect(AppModel.speakerName(2, in: t) == "Spreker 2" || AppModel.speakerName(2, in: t) == "Speaker 2")
        let undo = undoManager()
        await step(undo) { #expect(await model.renameSpeaker(id, speaker: 1, to: "Anna", undo: undo) == nil) }
        #expect(AppModel.speakerName(1, in: model.transcripts[id]!) == "Anna")
        // Saved, so it is there after a relaunch.
        await model.saved()
        let stored = try #require(try await model.store.transcript(for: id))
        #expect(stored.speakers.first?.name == "Anna")
        undo.undo()
        #expect(model.transcripts[id]?.speakers.first?.name == nil)
        undo.redo()
        #expect(model.transcripts[id]?.speakers.first?.name == "Anna")
        undo.undo()
        await model.saved()
        #expect(try await model.store.transcript(for: id)?.speakers.first?.name == nil)
    }

    @Test func theSameNameTwiceAsksToMerge() async throws {
        let (model, id) = try await recorded()
        await model.renameSpeaker(id, speaker: 1, to: "Anna")
        // Speaker 3 is also Anna: nothing changes until the user says what they mean.
        #expect(await model.renameSpeaker(id, speaker: 3, to: " anna ") == 1)
        #expect(model.transcripts[id]?.speakers.first { $0.id == 3 }?.name == nil)
        await model.mergeSpeakers(id, from: 3, into: 1)
        #expect(speakers(model, id) == [1, 2])
        // Or two people with the same name.
        #expect(await model.renameSpeaker(id, speaker: 2, to: "Anna", force: true) == nil)
        #expect(model.transcripts[id]?.speakers.map(\.name) == ["Anna", "Anna"])
    }

    @Test func aParagraphCanGoToSomeoneElse() async throws {
        let (model, id) = try await recorded()
        let t = try #require(await model.transcript(for: id))
        let paragraph = try #require(transcriptParagraphs(transcript: t).first { $0.speaker == 2 })
        let undo = undoManager()
        await step(undo) { await model.setSpeaker(id, of: paragraph, to: nil, undo: undo) }
        #expect(speakers(model, id).contains(4))
        let moved = transcriptParagraphs(transcript: model.transcripts[id]!).first { $0.start == paragraph.start }
        #expect(moved?.speaker == 4)
        undo.undo()
        #expect(!speakers(model, id).contains(4))
    }

    @Test func selectedWordsCanGoToSomeoneElse() async throws {
        let (model, id) = try await recorded()
        let t = try #require(await model.transcript(for: id))
        let before = t.segments.flatMap(\.sentences).flatMap { s in s.words.map { (s.speaker, $0) } }
        // A word in the middle of what one person says, to someone else.
        let i = try #require(before.indices.dropFirst().dropLast().first {
            before[$0 - 1].0 == before[$0].0 && before[$0].0 == before[$0 + 1].0
        })
        let own = before[i].0
        let other = try #require(t.speakers.first { $0.id != own }?.id)
        let undo = undoManager()
        await step(undo) { await model.giveWords(id, first: UInt32(i), count: 1, to: other, undo: undo) }
        let changed = try #require(model.transcripts[id])
        let after = changed.segments.flatMap(\.sentences).flatMap { s in s.words.map { (s.speaker, $0) } }
        // The same words; only that one is someone else's, in a paragraph of its own.
        #expect(after.map(\.1) == before.map(\.1))
        #expect(after.map(\.0) == before.indices.map { $0 == i ? other : before[$0].0 })
        #expect(transcriptParagraphs(transcript: changed).count == transcriptParagraphs(transcript: t).count + 2)
        await model.saved()
        #expect(try await model.store.transcript(for: id) == changed)
        undo.undo()
        #expect(model.transcripts[id] == t)
    }
}

/// Models that are downloaded by their first load.
final class FakeDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var done: Bool { lock.withLock { count > 0 } }
    var loads: Int { lock.withLock { count } }

    /// Counts a load; its number, from 1.
    func attempt() -> Int { lock.withLock { count += 1; return count } }

    func load() -> Engines {
        lock.withLock { count += 1 }
        return .fake
    }
}
