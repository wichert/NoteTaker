import Testing
@testable import NoteTakerUI

@Test func selfTestPasses() async throws {
    let result = try await SelfTest.run()
    #expect(result.passed, "got \(result.segments) segments, \(result.words) words")
}
