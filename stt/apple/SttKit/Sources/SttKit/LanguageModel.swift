import Foundation
import FoundationModels

/// A language model that answers the core's suggestion requests (`LlmJob`, ADR 0007) with JSON
/// in the shape of `suggestionLlmSchema()`.
public protocol LanguageModel: Sendable {
    /// Whether it can run here and now.
    var isAvailable: Bool { get }
    func answer(_ job: LlmJob) async -> LlmAnswer
}

/// Apple's on-device model (Apple Intelligence), with guided generation.
public struct FoundationLanguageModel: LanguageModel {
    public init() {}

    public var isAvailable: Bool {
        let model = SystemLanguageModel.default
        return model.availability == .available && model.supportsLocale(Locale(identifier: "nl_NL"))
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

    private struct Answer: Encodable {
        struct Fix: Encodable { let old: String; let new: String }
        let fixes: [Fix]
    }

    public func answer(_ job: LlmJob) async -> LlmAnswer {
        let session = LanguageModelSession(instructions: job.instructions)
        do {
            let response = try await session.respond(
                to: job.prompt, generating: Fixes.self, options: GenerationOptions(samplingMode: .greedy))
            let answer = Answer(fixes: response.content.fixes.map { .init(old: $0.old, new: $0.new) })
            let json = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
            return .json(json: json)
        } catch LanguageModelError.contextSizeExceeded {
            return .tooLong
        } catch {
            return .failed
        }
    }
}

/// Answers every job with the same JSON, or with `answers[n]` for the n-th job (tests).
public final class FakeLanguageModel: LanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [LlmAnswer]
    private let rest: LlmAnswer
    public private(set) var prompts: [String] = []
    public let isAvailable: Bool

    public init(answers: [LlmAnswer] = [], otherwise: LlmAnswer = .json(json: #"{"fixes":[]}"#), available: Bool = true) {
        self.answers = answers
        self.rest = otherwise
        self.isAvailable = available
    }

    /// Fixes as (old, new) pairs, for every job.
    public convenience init(fixes: [(String, String)]) {
        let items = fixes.map { #"{"old":"\#($0.0)","new":"\#($0.1)"}"# }.joined(separator: ",")
        self.init(otherwise: .json(json: #"{"fixes":[\#(items)]}"#))
    }

    public func answer(_ job: LlmJob) async -> LlmAnswer {
        lock.withLock {
            prompts.append(job.prompt)
            return answers.isEmpty ? rest : answers.removeFirst()
        }
    }
}
