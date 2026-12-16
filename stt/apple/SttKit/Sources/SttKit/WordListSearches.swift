import Foundation

/// Where a word-list suggestion's word comes from (`StoredSuggestion.source`, ADR 0010): a
/// document of the recording's own list, a context's list, or a word typed for the recording.
/// The core keeps it as an opaque label; what a person reads is made in the UI.
public enum SuggestionSource: Hashable, Sendable {
    /// A document's file name (or the calendar's "Uitnodiging: …").
    case document(String)
    /// A context, by id: its name is looked up when shown, so a rename shows.
    case context(UUID)
    /// A word typed for the recording itself.
    case recording

    private static let documentPrefix = "document:"
    private static let contextPrefix = "context:"
    private static let recordingLabel = "recording"

    /// Reads a label written by ``label``; nil for none or one it doesn't know.
    public init?(label: String?) {
        guard let label else { return nil }
        if label == Self.recordingLabel {
            self = .recording
        } else if label.hasPrefix(Self.documentPrefix) {
            self = .document(String(label.dropFirst(Self.documentPrefix.count)))
        } else if label.hasPrefix(Self.contextPrefix),
                  let id = UUID(uuidString: String(label.dropFirst(Self.contextPrefix.count))) {
            self = .context(id)
        } else {
            return nil
        }
    }

    /// "document:<name>", "context:<uuid>" or "recording".
    public var label: String {
        switch self {
        case .document(let name): Self.documentPrefix + name
        case .context(let id): Self.contextPrefix + id.uuidString
        case .recording: Self.recordingLabel
        }
    }
}

/// A finished search for a transcript's word-list words (ADR 0010 section 2).
public struct WordListSearchResult: Sendable {
    /// The transcript with what was found added to its suggestions (kind `.wordList`).
    public let transcript: Transcript
    /// Every place considered and what became of it, for evaluation.
    public let verdicts: [SuggestionVerdict]
    /// How many new suggestions it made.
    public let found: Int
}

public enum WordListSearches {
    /// Looks for `terms` in a finished transcript and adds what it finds as suggestions (kind
    /// `.wordList`), never as silent changes. What only sounds like a word is checked against the
    /// recording's 16 kHz `audio` with `asr`'s scorer, by the final pass's rule (`boost`). Edited
    /// words are never proposed, and ignored suggestions are not made again. `language` is the
    /// language spoken (its sound key).
    public static func find(
        _ transcript: Transcript, terms: [WordListSearchTerm], language: SpokenLanguage,
        audio: any AudioSource, asr: any AsrEngine, boost: Float = defaultConfig().vocabularyBoost
    ) async throws -> WordListSearchResult {
        let search = SttWordListSearch(
            transcript: transcript, terms: terms, pieces: asr.tokenPieces, boost: boost, language: language)
        for job in search.jobs() {
            try Task.checkCancellation()
            let samples = try audio.read(Int(job.audio.startSample)..<Int(job.audio.endSample))
            let scores = try await asr.score(job, audio: samples)
            search.submitScores(jobId: job.jobId, scores: scores)
        }
        let verdicts = search.verdicts()
        return WordListSearchResult(
            transcript: search.result(), verdicts: verdicts,
            found: verdicts.filter { $0.verdict == "kept" }.count)
    }

    /// The terms to search for a recording: the words of `merged` that `applied` lacks (or
    /// whose alternatives it lacks), each with its `source`. A word added midway (`midway`) is
    /// looked for only before its first segment, since from there on it was used, as long as it
    /// was used with all the alternatives it has now. A midway word that is in `applied` too
    /// (taken away and given back during the recording) is looked for again, by the same rule,
    /// since the segments between missed it. Each text is searched once.
    public static func terms(
        merged: [WordListTerm], applied: [WordListTerm], midway: [MidwayTerm],
        source: (WordListTerm) -> SuggestionSource
    ) -> [WordListSearchTerm] {
        func searchTerm(_ term: WordListTerm) -> WordListSearchTerm {
            WordListSearchTerm(term: term.term, source: source(term).label, beforeSegment: firstUsed(term))
        }
        // The segment the word was used from as it is now: its latest midway entry, if that had
        // every alternative it has now. Nil: the whole transcript.
        func firstUsed(_ term: WordListTerm) -> UInt64? {
            guard let latest = midway.filter({ $0.text == term.text }).max(by: { $0.fromSegment < $1.fromSegment }),
                  Set(latest.alternatives).isSuperset(of: term.alternatives)
            else { return nil }
            return latest.fromSegment
        }
        var out: [WordListSearchTerm] = []
        var searched: Set<String> = []
        for term in WordListTerm.added(from: applied, to: merged) where !searched.contains(term.text) {
            out.append(searchTerm(term))
            searched.insert(term.text)
        }
        for entry in midway where !searched.contains(entry.text) {
            guard let term = merged.first(where: { $0.text == entry.text }) else { continue }
            out.append(searchTerm(term))
            searched.insert(entry.text)
        }
        return out
    }
}
