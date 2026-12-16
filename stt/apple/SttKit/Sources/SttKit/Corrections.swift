import Foundation

/// A person's fix and the other places in the recording it may apply to (ADR 0006). The core
/// finds them; the places that only sound like the fix are checked against the audio with the
/// same scoring as word lists.
public struct CorrectionSearch: Sendable {
    public let edit: Edit
    /// In time order; `checked` ones are suggested.
    public let proposals: [Proposal]
    private let correction: SttCorrection

    init(edit: Edit, proposals: [Proposal], correction: SttCorrection) {
        self.edit = edit
        self.proposals = proposals
        self.correction = correction
    }

    /// The transcript with the fix and the `accepted` proposals (by `Proposal.id`) written.
    public func apply(accepted: [UInt32]) -> Transcript {
        correction.apply(accepted: accepted)
    }
}

public enum Corrections {
    /// Searches `transcript` for other places the fix `edit` may apply to. `audio` is the
    /// recording's 16 kHz audio (`RecordingStore.analysisURL`); `language` is the language
    /// spoken, whose sound key decides what sounds like the fix.
    public static func search(
        _ transcript: Transcript, edit: Edit, audio: any AudioSource, asr: any AsrEngine,
        boost: Float = correctionBoost(), language: SpokenLanguage = .nl
    ) async throws -> CorrectionSearch {
        let correction = SttCorrection(
            transcript: transcript, edit: edit, pieces: asr.tokenPieces, boost: boost, language: language)
        for job in correction.jobs() {
            try Task.checkCancellation()
            let samples = try audio.read(Int(job.audio.startSample)..<Int(job.audio.endSample))
            let scores = try await asr.score(job, audio: samples)
            correction.submitScores(jobId: job.jobId, scores: scores)
        }
        return CorrectionSearch(edit: edit, proposals: correction.proposals(), correction: correction)
    }

    /// A plain edit: words `first..<first + count` become `text`, marked as written by a person.
    public static func edit(_ transcript: Transcript, first: UInt32, count: UInt32, text: String) -> Transcript {
        transcriptEditWords(transcript: transcript, first: first, count: count, text: text)
    }

    /// Whether fixing `wrong` to `right` changes more than punctuation: a hyphen, an apostrophe,
    /// a space between words or a letter's case counts. Only such a fix is searched for elsewhere.
    public static func changesWords(wrong: String, right: String) -> Bool {
        correctionChangesWords(wrong: wrong, right: right)
    }
}
