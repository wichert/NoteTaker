import Foundation
import NoteTakerUI
import Testing

/// Runs inside the iOS app (hosted tests): the app bundle links SttKit and the Rust core correctly.
struct NoteTakerAppTests {
    @Test func selfTestPassesInsideTheApp() async throws {
        let result = try await SelfTest.run()
        #expect(result.passed)
    }

    @Test func bundleIdentifier() {
        #expect(Bundle.main.bundleIdentifier == "biz.simplon.notetaker")
    }

    @Test func recordsInTheBackground() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        #expect(modes == ["audio"])
    }
}
