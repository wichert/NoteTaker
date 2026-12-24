import Foundation

/// A word-list entry: how to write it, and other ways it is written or said ("fluid audio" for
/// "FluidAudio").
public struct WordListTerm: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var text: String
    public var alternatives: [String]
    /// The document the word was found in (its file name), or nil for a word typed in.
    public var source: String?
    /// When the word came on the list, or nil for one from before this was kept. Only for the
    /// order the list is shown in: two lists are compared by their words (``added(from:to:)``).
    public var added: Date?

    /// `added` is kept to the second, as the library's files write it: a list read back equals
    /// the one saved.
    public init(
        id: UUID = UUID(), text: String, alternatives: [String] = [], source: String? = nil, added: Date? = nil
    ) {
        self.id = id
        self.text = text
        self.alternatives = alternatives
        self.source = source
        self.added = added.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    /// For the core.
    public var term: Term { Term(text: text, alternatives: alternatives) }

    enum CodingKeys: String, CodingKey { case id, text, alternatives, source, added }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try c.decode(String.self, forKey: .text)
        alternatives = try c.decodeIfPresent([String].self, forKey: .alternatives) ?? []
        source = try c.decodeIfPresent(String.self, forKey: .source)
        added = try c.decodeIfPresent(Date.self, forKey: .added)
    }

    /// The lists merged (ADR 0010), in order: each text once, with the first entry's id,
    /// source and date and the alternatives of all of them; texts and alternatives trimmed, empty
    /// ones dropped. A recording's own list comes first, then its context's.
    public static func merged(_ lists: [[WordListTerm]]) -> [WordListTerm] {
        var out: [WordListTerm] = []
        var index: [String: Int] = [:]
        for list in lists {
            for term in list {
                let text = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let alternatives = term.alternatives
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let i: Int
                if let known = index[text] {
                    i = known
                } else {
                    i = out.count
                    index[text] = i
                    out.append(WordListTerm(id: term.id, text: text, source: term.source, added: term.added))
                }
                for alternative in alternatives where !out[i].alternatives.contains(alternative) {
                    out[i].alternatives.append(alternative)
                }
            }
        }
        return out
    }

    /// The words of `merged` that `applied` lacks, or whose alternatives it lacks: a word that
    /// changed counts as added. Words only in `applied` (removed since) are not.
    public static func added(from applied: [WordListTerm], to merged: [WordListTerm]) -> [WordListTerm] {
        var known: [String: Set<String>] = [:]
        for term in applied { known[term.text, default: []].formUnion(term.alternatives) }
        return merged.filter { term in
            guard let alternatives = known[term.text] else { return true }
            return !term.alternatives.allSatisfy(alternatives.contains)
        }
    }
}

/// A named list of words that occur in the user's recordings (names, jargon). Lists that are
/// in use apply to new recordings and imports. Before ADR 0010 these were stored in
/// `word-lists.json`; they are read once, to migrate them to contexts.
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
        WordListTerm.merged(lists.filter(\.inUse).map(\.terms))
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

    /// This configuration with a recording's merged words and its language (ADR 0010).
    public func with(wordList terms: [WordListTerm], language: SpokenLanguage) -> CoreConfig {
        var config = with(wordList: terms)
        config.language = language
        return config
    }
}
