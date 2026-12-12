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
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    @Test func importsRenamesAndDeletes() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await model.start()
        #expect(model.setup == .ready)

        let ids = await model.importFiles([try wav("Overleg.wav", seconds: 8)])
        let id = try #require(ids.first)
        #expect(model.recording(id)?.title == "Overleg")
        try await waitUntil { model.recording(id)?.state == .ready }
        #expect(model.importProgress[id] == nil && model.queue.isEmpty)
        let transcript = try #require(await model.transcript(for: id))
        #expect(!transcript.segments.isEmpty)

        await model.rename(id, to: "  Projectoverleg  ")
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

    @Test func setupIsNeededWithoutModels() async {
        let models = ModelProvider(isDownloaded: { false }, load: { _ in .fake })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        await model.start()
        #expect(model.setup == .needed)
        model.downloadModels()
        for _ in 0..<100 where model.setup != .ready { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(model.setup == .ready)
    }

    @Test func formatting() {
        #expect(Formatting.clock(3845) == "1:04:05")
        #expect(Formatting.clock(65) == "1:05")
    }
}
