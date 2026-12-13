import Foundation
import Testing
@testable import SttKit

/// The word-list scorer's decoder and joint as matrix products against Core ML's, on the real
/// Parakeet models. Runs only where the models are downloaded (not in CI).
struct ParakeetMatrixTests {
    static let directory = SpeechModels().asrDirectory
    static let downloaded = FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("JointDecisionv3.mlmodelc").path)

    @Test(.enabled(if: downloaded)) func matrixScoringMatchesCoreML() async throws {
        let scorer = try #require(try await ParakeetScorer.load(from: Self.directory))
        let samples = Array(syntheticAudio(seconds: 6, seed: 3))
        let d = try #require(try scorer.matrixDifferences(samples: samples, context: [412, 2048, 77, 5310, 19]))
        // fp16 weights: Core ML computes in half precision.
        #expect(d.decoder < 0.02)
        #expect(d.joint < 0.5)
        #expect(Double(d.sameBest) >= 0.9 * Double(d.frames))
    }
}
