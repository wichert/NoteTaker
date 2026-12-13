@_exported import SttCoreBindings

/// A speech recognizer the session host runs `RunAsr` work items on.
public protocol AsrEngine: Sendable {
    /// Transcribes 16 kHz mono samples. Token times are in seconds from the first sample.
    func transcribe(_ samples: [Float]) async throws -> AsrResult
    /// The model's token pieces by id, for word lists. Empty if the engine cannot score.
    var tokenPieces: [String] { get }
    /// For a `RunScoring` work item: per candidate, how well each of its token sequences fits
    /// its stretch of audio. `audio` is the job's `audio` range.
    func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]]
}

extension AsrEngine {
    public var tokenPieces: [String] { [] }
    /// No scores: the core keeps what was written.
    public func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] { [] }
}

/// Answers every work item with placeholder words (3 per second). For tests and previews.
/// Word-list terms always win their scoring, unless `preferWritten`.
public struct FakeAsrEngine: AsrEngine {
    private let preferWritten: Bool

    public init(preferWritten: Bool = false) {
        self.preferWritten = preferWritten
    }

    public func transcribe(_ samples: [Float]) async throws -> AsrResult {
        fakeAsr(numSamples: UInt64(samples.count))
    }

    public var tokenPieces: [String] { fakePieces() }

    public func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] {
        job.candidates.map { fakeScores(candidate: $0, preferWritten: preferWritten) }
    }
}
