import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Free space, a second copy of the app, and files that cannot be read
/// (docs/release/crash-safety.md).
@MainActor
struct SafetyTests {
    let t = AppModelTests()
    var base: URL { t.base }

    func model(space: DiskSpace, input: AudioInput = .fake(syntheticAudio(seconds: 30, seed: 3)), exclusive: Bool = false)
        async -> AppModel {
        let model = AppModel(
            store: RecordingStore(baseDirectory: base), models: .fake, input: input, space: space, exclusive: exclusive)
        await model.start()
        return model
    }

    @Test func littleRoomAsksBeforeRecording() async throws {
        let model = await model(space: .fixed(300_000_000))
        await model.startRecording()
        #expect(model.lowSpaceWarning && model.active == nil && model.recordings.isEmpty)
        await model.startRecording(anyway: true)
        #expect(model.active != nil)
        await model.stopRecording()
        #expect(model.recordings.first?.state == .ready)
    }

    @Test func noRoomRefusesToRecord() async throws {
        let model = await model(space: .fixed(50_000_000))
        await model.startRecording()
        #expect(model.recordingError != nil && model.active == nil && model.recordings.isEmpty)
        #expect(!model.lowSpaceWarning)
    }

    @Test func aDiskFillingUpStopsTheRecordingAndKeepsIt() async throws {
        // Room when recording starts and at its first check; then the disk is full.
        let checks = Counter()
        let model = await model(
            space: DiskSpace { _ in checks.next() < 2 ? 10_000_000_000 : 50_000_000 },
            input: .fake(syntheticAudio(seconds: 90, seed: 3)))
        await model.startRecording()
        let id = try #require(model.active?.id)
        try await t.waitUntil { model.active == nil }
        #expect(model.recordingError != nil)
        let done = try #require(model.recording(id))
        #expect(done.state == .ready)
        #expect(abs(done.duration - 60) < 0.5)
    }

    @Test func anImportThatDoesNotFitIsRefused() async throws {
        let model = await model(space: .fixed(DiskSpace.stopBelow + 1_000))
        let ids = await model.importFiles([try t.wav("Overleg.wav", seconds: 8)])
        #expect(ids.isEmpty && model.recordings.isEmpty)
        #expect(model.recordingError?.contains("Overleg.wav") == true)
    }

    @Test func aSecondCopyOfTheAppOnlyExplains() async throws {
        let first = await model(space: .fixed(10_000_000_000), exclusive: true)
        let second = await model(space: .fixed(10_000_000_000), exclusive: true)
        #expect(!first.libraryInUse && second.libraryInUse)
        #expect(first.setup == .ready)
    }

    @Test func anUnreadableTranscriptIsSaidSoAndLeftAlone() async throws {
        let model = await model(space: .fixed(10_000_000_000))
        let id = try #require(await model.importFiles([try t.wav("Overleg.wav", seconds: 8)]).first)
        try await t.waitUntil { model.recording(id)?.state == .ready }
        let file = model.store.folder(for: id).appendingPathComponent("transcript.json")
        try Data("{ niet af".utf8).write(to: file)

        let reloaded = await self.model(space: .fixed(10_000_000_000))
        #expect(await reloaded.transcript(for: id) == nil)
        #expect(reloaded.unreadableTranscripts == [id])
        #expect(try Data(contentsOf: file) == Data("{ niet af".utf8))
    }

    @Test func aChangeThatCannotBeSavedIsSaidSo() async throws {
        let model = await model(space: .fixed(10_000_000_000))
        // The library folder cannot be written to (as on a full or failing disk).
        let library = model.store.root.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: library.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: library.path) }
        _ = model.newWordList(select: false)
        await model.saved()
        #expect(model.saveError != nil)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { defer { n += 1 }; return n } }
}
