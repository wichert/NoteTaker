import Foundation

/// The words for a transcription that may change while it runs (ADR 0010): set by the app, read
/// before each step. After the run, ``midway`` holds the words added while it ran.
public final class VocabularyFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var current: [WordListTerm]
    private var changes = 0
    private var added: [MidwayTerm] = []
    private var stepHook: (@Sendable (Int) -> Void)?

    public init(_ terms: [WordListTerm]) {
        current = terms
    }

    /// Gives the transcription new words, used from its next step on.
    public func set(_ terms: [WordListTerm]) {
        lock.withLock {
            current = terms
            changes += 1
        }
    }

    public var terms: [WordListTerm] { lock.withLock { current } }

    /// The words added while the transcription ran, each with the first segment it was used for.
    /// Written when the transcription is done.
    public internal(set) var midway: [MidwayTerm] {
        get { lock.withLock { added } }
        set { lock.withLock { added = newValue } }
    }

    /// The words and their version, read together. The version goes up with every ``set(_:)``.
    func snapshot() -> (terms: [WordListTerm], version: Int) { lock.withLock { (current, changes) } }

    /// Tests only: called by `FileTranscription` after each step (its index), before it reads the
    /// feed again.
    var afterStep: (@Sendable (Int) -> Void)? {
        get { lock.withLock { stepHook } }
        set { lock.withLock { stepHook = newValue } }
    }
}

extension MidwayTerm {
    /// The words of `vocabulary` added while `transcript` was made (ADR 0010 D8): from a segment
    /// after the first, with a segment before it in the transcript. A word given before anything
    /// was said was used everywhere.
    static func midway(_ vocabulary: [VocabularyTerm], in transcript: Transcript) -> [MidwayTerm] {
        guard let first = transcript.segments.map(\.id).min() else { return [] }
        return vocabulary
            .filter { $0.fromSegment > 0 && first < $0.fromSegment }
            .map { MidwayTerm(text: $0.term.text, alternatives: $0.term.alternatives, fromSegment: $0.fromSegment) }
    }
}
