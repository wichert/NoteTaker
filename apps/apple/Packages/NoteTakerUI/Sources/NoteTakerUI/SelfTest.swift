import SttKit
import SwiftUI

/// Runs ten synthetic minutes through the speech core with a placeholder recognizer, to check that
/// the app, SttKit and the Rust core are wired together. The numbers must match the core's own
/// reference test (`synthetic_round_trip_reference`: 88 segments, 907 words).
public enum SelfTest {
    public struct Result: Sendable, Equatable {
        public let segments: Int
        public let words: Int
        public let seconds: Double
        public var passed: Bool { segments == 88 && words == 907 }
    }

    public static func run() async throws -> Result {
        let audio = syntheticAudio(seconds: 600, seed: 42)
        let start = ContinuousClock.now
        var segments = 0
        var words = 0
        for try await event in SessionHost.transcribe(audio, asr: FakeAsrEngine()) {
            if case .finalized(let segment) = event {
                segments += 1
                words += segment.sentences.reduce(0) { $0 + $1.words.count }
            }
        }
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return Result(segments: segments, words: words, seconds: seconds)
    }
}

/// Help → Run self-test.
public struct SelfTestView: View {
    @State private var result: SelfTest.Result?
    @State private var failure: String?

    public init() {}

    public var body: some View {
        VStack(spacing: 12) {
            if let result {
                Image(systemName: result.passed ? "checkmark.circle" : "xmark.circle")
                    .font(.largeTitle)
                    .foregroundStyle(result.passed ? .green : .red)
                Text(result.passed ? "Alles werkt" : "Er klopt iets niet", bundle: .module).font(.headline)
                Text("\(result.segments) fragmenten, \(result.words) woorden in \(result.seconds, format: .number.precision(.fractionLength(1))) s", bundle: .module)
                    .foregroundStyle(.secondary)
            } else if let failure {
                Text(failure).foregroundStyle(.red)
            } else {
                ProgressView { Text("Zelftest loopt…", bundle: .module) }
            }
        }
        .padding(32)
        .frame(minWidth: 320)
        .task {
            do { result = try await SelfTest.run() } catch { failure = error.localizedDescription }
        }
    }
}
