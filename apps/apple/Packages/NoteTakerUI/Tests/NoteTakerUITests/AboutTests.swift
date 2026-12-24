import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// The iOS settings' "Controle" and "Over Notulist" (mockups-ios 5a): the version, the size of
/// speech recognition, and when the self-test may run.
@MainActor
struct AboutTests {
    let prepare = PrepareTests()

    @Test func theVersionIsTheMarketingVersionAndTheBuild() {
        #expect(AppVersion.text(["CFBundleShortVersionString": "1.0", "CFBundleVersion": "412"]) == "1.0 (412)")
        // No build, or the same number twice: the version alone.
        #expect(AppVersion.text(["CFBundleShortVersionString": "1.0"]) == "1.0")
        #expect(AppVersion.text(["CFBundleShortVersionString": "1.0", "CFBundleVersion": "1.0"]) == "1.0")
        // Unknown: no row.
        #expect(AppVersion.text(["CFBundleVersion": "412"]) == nil)
        #expect(AppVersion.text(nil) == nil)
    }

    @Test func theModelsSizeIsMeasuredOnDisk() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let models = ModelProvider.real(SpeechModels(baseDirectory: base))
        // Nothing downloaded: unknown, so the row is hidden.
        #expect(await models.diskUsage() == nil)

        let folder = base.appendingPathComponent("Models/some-model", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 100_000).write(to: folder.appendingPathComponent("weights.bin"))
        let size = try #require(await models.diskUsage())
        #expect(size >= 100_000)
    }

    @Test func theModelsSizeComesFromTheProvider() async {
        let unknown = AppModel(store: prepare.docs.store, models: .fake, defaults: prepare.docs.defaults)
        #expect(await unknown.modelsSize() == nil)
        var models = ModelProvider.fake
        models.diskUsage = { 512_000_000 }
        let known = AppModel(store: prepare.docs.store, models: models, defaults: prepare.docs.defaults)
        #expect(await known.modelsSize() == 512_000_000)
    }

    @Test func theSelfTestWaitsForTheRecording() async throws {
        let model = await prepare.model()
        #expect(model.canRunSelfTest)
        _ = await model.startRecording()
        #expect(model.active != nil && !model.canRunSelfTest)
        await model.stopRecording()
        // Not while it is finished either.
        try await prepare.fix.waitUntil { model.active == nil }
        #expect(model.canRunSelfTest)
        try await prepare.docs.idle(model)
    }
}
