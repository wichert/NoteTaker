import Foundation

/// A word-list entry: how to write it, and other ways it is written or said ("fluid audio" for
/// "FluidAudio").
public struct WordListTerm: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var text: String
    public var alternatives: [String]

    public init(id: UUID = UUID(), text: String, alternatives: [String] = []) {
        self.id = id
        self.text = text
        self.alternatives = alternatives
    }

    /// For the core.
    public var term: Term { Term(text: text, alternatives: alternatives) }

    enum CodingKeys: String, CodingKey { case id, text, alternatives }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try c.decode(String.self, forKey: .text)
        alternatives = try c.decodeIfPresent([String].self, forKey: .alternatives) ?? []
    }
}

/// A named list of words that occur in the user's recordings (names, jargon). Lists that are
/// in use apply to new recordings and imports.
public struct WordList: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var title: String
    public var terms: [WordListTerm]
    public var inUse: Bool

    public init(id: UUID = UUID(), title: String, terms: [WordListTerm] = [], inUse: Bool = true) {
        self.id = id
        self.title = title
        self.terms = terms
        self.inUse = inUse
    }

    /// The terms of the lists in use, each text once (the first list's alternatives win, others
    /// are added), without empty ones.
    public static func terms(inUse lists: [WordList]) -> [WordListTerm] {
        var out: [WordListTerm] = []
        for list in lists where list.inUse {
            for term in list.terms {
                let text = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let alternatives = term.alternatives
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if let i = out.firstIndex(where: { $0.text == text }) {
                    out[i].alternatives += alternatives.filter { !out[i].alternatives.contains($0) }
                } else {
                    out.append(WordListTerm(id: term.id, text: text, alternatives: alternatives))
                }
            }
        }
        return out
    }

    /// A word list file for `apple-eval` and `eval/recordings/`: one term per line, its
    /// alternatives after `|`, separated by `|` too. Empty lines and lines starting with `#` are
    /// skipped.
    public static func parse(text: String) -> [WordListTerm] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let parts = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first, !first.isEmpty else { return nil }
            return WordListTerm(text: first, alternatives: parts.dropFirst().filter { !$0.isEmpty })
        }
    }
}

extension CoreConfig {
    /// This configuration with `terms` as its word list.
    public func with(wordList terms: [WordListTerm]) -> CoreConfig {
        var config = self
        config.vocabulary = terms.map(\.term)
        return config
    }
}
