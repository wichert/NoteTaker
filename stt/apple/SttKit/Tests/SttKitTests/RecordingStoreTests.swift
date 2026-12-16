import Foundation
import Testing
@testable import SttKit

struct RecordingStoreTests {
    let base: URL = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitStore-\(UUID().uuidString)")

    @Test func importsTranscribesAndStoresARecording() async throws {
        let wav = try FileTranscriptionTests().writeWav(seconds: 6)
        let store = RecordingStore(baseDirectory: base)
        let added = try await store.add(copying: wav)
        #expect(added.title == "tone")
        #expect(added.state == .importing)
        #expect(await store.all().map(\.id) == [added.id])

        var progress: [Double] = []
        var done: Recording?
        for try await event in RecordingImport.run(added, store: store, engines: .fake) {
            switch event {
            case .progress(let p): progress.append(p)
            case .finished(let r): done = r
            case .transcript: break
            }
        }
        let recording = try #require(done)
        #expect(recording.state == .ready)
        #expect(abs(recording.duration - 6) < 0.05)
        #expect(recording.wordCount > 0)
        #expect(progress.last == 1 && progress == progress.sorted())
        let transcript = try #require(try await store.transcript(for: recording.id))
        #expect(Int(transcriptWordCount(transcript: transcript)) == recording.wordCount)
        #expect(await store.all() == [recording])

        try await store.delete(recording.id)
        #expect(await store.all().isEmpty)
    }

    @Test func anImportKeepsATitleGivenMeanwhile() async throws {
        let wav = try FileTranscriptionTests().writeWav(seconds: 4)
        let store = RecordingStore(baseDirectory: base)
        let added = try await store.add(copying: wav)
        let renamed = try #require(try await store.rename(added.id, to: "Overleg"))
        #expect(renamed.state == .importing && renamed.duration == added.duration)

        var done: Recording?
        for try await event in RecordingImport.run(added, store: store, engines: .fake) {
            if case .finished(let r) = event { done = r }
        }
        #expect(done?.title == "Overleg" && done?.state == .ready)
        #expect(await store.all().map(\.title) == ["Overleg"])

        #expect(try await store.rename(UUID(), to: "Niets") == nil)
        #expect(await store.all().count == 1)
    }

    @Test func aSaveKeepsWordsAndContextGivenMeanwhile() async throws {
        let wav = try FileTranscriptionTests().writeWav(seconds: 4)
        let store = RecordingStore(baseDirectory: base)
        let first = UUID(), second = UUID()
        let words = [WordListTerm(text: "Zuidrand", source: "agenda.pdf")]
        let added = try await store.add(copying: wav, context: first)
        // Moved, and given words of its own, while it is imported.
        let changed = try #require(try await store.update(added.id) { r in
            r.contextId = second
            r.words = words
        })
        #expect(changed.contextId == second && changed.state == .importing)

        var done: Recording?
        for try await event in RecordingImport.run(added, store: store, engines: .fake) {
            if case .finished(let r) = event { done = r }
        }
        #expect(done?.contextId == second && done?.words == words && done?.state == .ready)
        let stored = try #require(await store.all().first)
        #expect(stored.contextId == second && stored.words == words)
    }

    @Test func updateLeavesADamagedFileAlone() async throws {
        let store = RecordingStore(baseDirectory: base)
        let recording = try await store.addRecording(title: "Overleg")
        let url = store.metadataURL(for: recording.id)
        try Data("{ niet af".utf8).write(to: url)
        #expect(try await store.update(recording.id) { $0.title = "Nieuw" } == nil)
        #expect(try Data(contentsOf: url) == Data("{ niet af".utf8))
        #expect(try await store.update(UUID()) { $0.title = "Niets" } == nil)
        #expect(await store.all().map(\.isDamaged) == [true])
    }

    @Test func aFailedImportSaysWhy() async throws {
        let text = base.appendingPathComponent("in").appendingPathExtension("txt")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try "geen geluid".write(to: text, atomically: true, encoding: .utf8)
        let store = RecordingStore(baseDirectory: base)
        let added = try await store.add(copying: text)
        await #expect(throws: (any Error).self) {
            for try await _ in RecordingImport.run(added, store: store, engines: .fake) {}
        }
        let stored = try #require(await store.all().first)
        #expect(stored.state == .failed)
        #expect(stored.failure != nil)
    }

    @Test func modelsAreNotDownloadedInAnEmptyFolder() {
        let models = SpeechModels(baseDirectory: base)
        #expect(!models.isDownloaded)
        #expect(models.modelsDirectory.lastPathComponent == "Models")
    }
}
