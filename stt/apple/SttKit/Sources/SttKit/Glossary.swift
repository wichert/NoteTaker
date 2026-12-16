import Foundation

/// The names and terms in a meeting's documents, for a word list (ADR 0010 section 4): the
/// core's rules, and the on-device model where it runs. The core checks every word the model
/// gives, and ranks them all.
public enum Glossary {
    /// The words the rules find in `text`, ranked and cut at `glossaryMaxTerms()`. `pieces` are
    /// the speech model's token pieces (`AsrEngine.tokenPieces`; empty: words it doesn't know
    /// are not looked for); `language` is the document's.
    public static func rules(_ text: String, pieces: [String], language: SpokenLanguage) -> [FoundTerm] {
        glossaryTermsFromText(text: text, pieces: pieces, language: language)
    }

    /// The rules, then the model's words (in blocks of about 350 words) where it runs for
    /// `language`. `rulesFound` gets the rules' words first, so they can be shown while the
    /// model runs. The verdicts say what became of each word the model gave, for evaluation.
    public static func find(
        _ text: String, pieces: [String], language: SpokenLanguage, model: any LanguageModel,
        rulesFound: @Sendable ([FoundTerm]) -> Void = { _ in }
    ) async throws -> (terms: [FoundTerm], verdicts: [TermVerdict]) {
        let search = SttGlossarySearch(text: text, pieces: pieces, language: language)
        let rules = search.rules()
        rulesFound(rules)
        guard model.isAvailable(for: language) else { return (rules, []) }
        while let job = search.llmJobs().first {
            try Task.checkCancellation()
            search.submitLlm(jobId: job.jobId, answer: await model.answer(job))
        }
        return (search.result(), search.verdicts())
    }

    /// Several documents' words as one list: each text once, ranked, cut at `limit`.
    public static func merge(_ lists: [[FoundTerm]], limit: Int = Int(glossaryMaxTerms())) -> [FoundTerm] {
        glossaryMerge(lists: lists, limit: UInt32(clamping: max(limit, 0)))
    }

    /// As word-list entries with their `source` (the document's file name). A document says
    /// how a word is written, not how it is said, so there are no alternatives.
    public static func words(_ found: [FoundTerm], source: String) -> [WordListTerm] {
        found.map { WordListTerm(text: $0.text, source: source) }
    }
}
