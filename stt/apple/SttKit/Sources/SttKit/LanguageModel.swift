import Foundation
import FoundationModels

/// A language model that answers the core's requests (`LlmJob`): fixes for a transcript
/// (ADR 0007, JSON in the shape of `suggestionLlmSchema()`) and names and terms in a document
/// (ADR 0010, in the shape of `glossaryLlmSchema()`), by the job's `kind` and `language`.
public protocol LanguageModel: Sendable {
    /// Whether it can run here and now for text in `language`.
    func isAvailable(for language: SpokenLanguage) -> Bool
    func answer(_ job: LlmJob) async -> LlmAnswer
}

extension LanguageModel {
    /// Whether it can run here and now for Dutch.
    public var isAvailable: Bool { isAvailable(for: .nl) }
}

/// Apple's on-device model (Apple Intelligence), with guided generation.
public struct FoundationLanguageModel: LanguageModel {
    public init() {}

    public func isAvailable(for language: SpokenLanguage) -> Bool {
        let model = SystemLanguageModel.default
        let locale = switch language {
        case .nl: Locale(identifier: "nl_NL")
        case .en: Locale(identifier: "en_US")
        }
        return model.availability == .available && model.supportsLocale(locale)
    }

    @Generable
    struct Fix {
        @Guide(description: "Eén tot vier woorden letterlijk uit de tekst")
        var old: String
        @Guide(description: "Wat er gezegd moet zijn")
        var new: String
    }

    @Generable
    struct Fixes {
        @Guide(description: "Verbeteringen; leeg als alles klopt", .maximumCount(8))
        var fixes: [Fix]
    }

    @Generable
    struct FixEn {
        @Guide(description: "One to four words exactly as in the text")
        var old: String
        @Guide(description: "What must have been said")
        var new: String
    }

    @Generable
    struct FixesEn {
        @Guide(description: "Corrections; empty if everything is right", .maximumCount(8))
        var fixes: [FixEn]
    }

    @Generable
    struct Terms {
        @Guide(description: "Namen en vaktermen letterlijk uit de tekst", .maximumCount(40))
        var terms: [String]
    }

    @Generable
    struct TermsEn {
        @Guide(description: "Names and terms exactly as in the text", .maximumCount(40))
        var terms: [String]
    }

    private struct FixesAnswer: Encodable {
        struct Fix: Encodable { let old: String; let new: String }
        let fixes: [Fix]
    }

    private struct TermsAnswer: Encodable {
        let terms: [String]
    }

    public func answer(_ job: LlmJob) async -> LlmAnswer {
        switch (job.kind, job.language) {
        case (.fixes, .nl):
            await respond(to: job, generating: Fixes.self) {
                FixesAnswer(fixes: $0.fixes.map { .init(old: $0.old, new: $0.new) })
            }
        case (.fixes, .en):
            await respond(to: job, generating: FixesEn.self) {
                FixesAnswer(fixes: $0.fixes.map { .init(old: $0.old, new: $0.new) })
            }
        case (.terms, .nl):
            await respond(to: job, generating: Terms.self) { TermsAnswer(terms: $0.terms) }
        case (.terms, .en):
            await respond(to: job, generating: TermsEn.self) { TermsAnswer(terms: $0.terms) }
        }
    }

    /// Runs `job` greedily into `Content`, and gives it to the core as JSON.
    private func respond<Content: Generable, Answer: Encodable>(
        to job: LlmJob, generating: Content.Type, encode: (Content) -> Answer
    ) async -> LlmAnswer {
        let session = LanguageModelSession(instructions: job.instructions)
        do {
            let response = try await session.respond(
                to: job.prompt, generating: Content.self, options: GenerationOptions(samplingMode: .greedy))
            let json = String(decoding: try JSONEncoder().encode(encode(response.content)), as: UTF8.self)
            return .json(json: json)
        } catch LanguageModelError.contextSizeExceeded {
            return .tooLong
        } catch {
            return .failed
        }
    }
}

/// Answers every job with the same JSON, or with `answers[n]` for the n-th job (tests). Jobs
/// for terms get `terms` once `answers` is used up.
public final class FakeLanguageModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [LlmAnswer]
    private let rest: LlmAnswer
    private let termsAnswer: LlmAnswer
    private var asked: [LlmJob] = []
    /// Whether it runs at all; and the languages it supports.
    public let available: Bool
    public let languages: Set<SpokenLanguage>

    public init(
        answers: [LlmAnswer] = [], otherwise: LlmAnswer = .json(json: #"{"fixes":[]}"#),
        terms: LlmAnswer = .json(json: #"{"terms":[]}"#), available: Bool = true,
        languages: Set<SpokenLanguage> = [.nl, .en]
    ) {
        self.answers = answers
        self.rest = otherwise
        self.termsAnswer = terms
        self.available = available
        self.languages = languages
    }

    /// Fixes as (old, new) pairs, for every job.
    public convenience init(fixes: [(String, String)]) {
        let items = fixes.map { #"{"old":"\#($0.0)","new":"\#($0.1)"}"# }.joined(separator: ",")
        self.init(otherwise: .json(json: #"{"fixes":[\#(items)]}"#))
    }

    /// These names and terms, for every job for terms.
    public convenience init(terms: [String]) {
        let data = (try? JSONSerialization.data(withJSONObject: ["terms": terms])) ?? Data()
        self.init(terms: .json(json: String(decoding: data, as: UTF8.self)))
    }

    /// The jobs it answered, in order.
    public var jobs: [LlmJob] { lock.withLock { asked } }
    /// Their prompts.
    public var prompts: [String] { jobs.map(\.prompt) }

    public func isAvailable(for language: SpokenLanguage) -> Bool {
        available && languages.contains(language)
    }

    public func answer(_ job: LlmJob) async -> LlmAnswer {
        lock.withLock {
            asked.append(job)
            if !answers.isEmpty { return answers.removeFirst() }
            return job.kind == .terms ? termsAnswer : rest
        }
    }
}
