import NoteTakerUI
import Foundation
import Testing

/// Runs inside the app (hosted tests): the app bundle links SttKit and the Rust core correctly.
struct NoteTakerAppTests {
    @Test func selfTestPassesInsideTheApp() async throws {
        let result = try await SelfTest.run()
        #expect(result.passed)
    }

    @Test func bundleIdentifier() {
        #expect(Bundle.main.bundleIdentifier == "biz.simplon.notetaker")
    }
}
