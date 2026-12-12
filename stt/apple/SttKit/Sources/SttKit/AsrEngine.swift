@_exported import SttCoreBindings

/// A speech recognizer the session host runs `RunAsr` work items on.
public protocol AsrEngine: Sendable {
    /// Transcribes 16 kHz mono samples. Token times are in seconds from the first sample.
    func transcribe(_ samples: [Float]) async throws -> AsrResult
}

/// Answers every work item with placeholder words (3 per second). For tests and previews.
public struct FakeAsrEngine: AsrEngine {
    public init() {}

    public func transcribe(_ samples: [Float]) async throws -> AsrResult {
        fakeAsr(numSamples: UInt64(samples.count))
    }
}
