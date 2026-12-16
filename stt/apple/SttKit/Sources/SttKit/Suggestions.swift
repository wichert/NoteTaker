import Foundation

/// A finished search for suggestions (ADR 0007).
public struct SuggestionResult: Sendable {
    /// The transcript with its suggestions (`Transcript.suggestions`), replacing earlier ones.
    public let transcript: Transcript
    /// Every proposal and what became of it, for evaluation.
    public let verdicts: [SuggestionVerdict]
    /// Seconds spent in the language model and in scoring.
    public let modelSeconds: Double
    public let scoringSeconds: Double
}

public enum Suggestions {
    /// Looks for words `transcript` probably got wrong: asks `model` about each block of text
    /// (the core validates its answers), adds names written two ways, and checks each against
    /// the recording's 16 kHz `audio` with `asr`'s scorer. `terms` are the recording's word
    /// lists; `language` is the language spoken. The model is asked only if it supports that
    /// language. Word-list suggestions already there are kept (ADR 0010).
    public static func find(
        _ transcript: Transcript, terms: [Term], audio: any AudioSource, asr: any AsrEngine,
        model: any LanguageModel, language: SpokenLanguage = .nl
    ) async throws -> SuggestionResult {
        let search = SttSuggestionSearch(
            transcript: transcript, terms: terms, pieces: asr.tokenPieces, language: language)
        let clock = ContinuousClock()
        var modelTime = Duration.zero
        var scoringTime = Duration.zero
        while let job = search.llmJobs().first {
            try Task.checkCancellation()
            let start = clock.now
            let answer = model.isAvailable(for: language) ? await model.answer(job) : .failed
            modelTime += clock.now - start
            search.submitLlm(jobId: job.jobId, answer: answer)
        }
        for job in search.scoreJobs() {
            try Task.checkCancellation()
            let start = clock.now
            let samples = try audio.read(Int(job.audio.startSample)..<Int(job.audio.endSample))
            let scores = try await asr.score(job, audio: samples)
            search.submitScores(jobId: job.jobId, scores: scores)
            scoringTime += clock.now - start
        }
        let seconds = { (d: Duration) in Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18 }
        return SuggestionResult(
            transcript: search.result(), verdicts: search.verdicts(),
            modelSeconds: seconds(modelTime), scoringSeconds: seconds(scoringTime))
    }

    /// The suggestions that still apply, in time order.
    public static func list(_ transcript: Transcript) -> [Suggestion] {
        transcriptSuggestions(transcript: transcript)
    }

    /// Takes suggestion `id` over: its words are written and marked as a person's.
    public static func accept(_ transcript: Transcript, id: UInt32) -> Transcript {
        transcriptAcceptSuggestion(transcript: transcript, id: id)
    }

    /// Ignores suggestion `id`; it is not made again.
    public static func dismiss(_ transcript: Transcript, id: UInt32) -> Transcript {
        transcriptDismissSuggestion(transcript: transcript, id: id)
    }

    /// Takes over every suggestion of `kind` that still applies ("Alles overnemen uit
    /// woordenlijsten" takes `.wordList` only).
    public static func acceptAll(_ transcript: Transcript, kind: SuggestionKind) -> Transcript {
        transcriptAcceptSuggestions(transcript: transcript, kind: kind)
    }

    /// For each word: whether it is written in the transcript, as written (its first letter may
    /// be a capital at a sentence start).
    public static func written(_ words: [String], in transcript: Transcript) -> [Bool] {
        transcriptContainsTerms(transcript: transcript, texts: words)
    }
}
