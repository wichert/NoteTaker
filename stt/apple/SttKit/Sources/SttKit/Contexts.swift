import Foundation

/// A group of recordings (a client, a project, a recurring meeting) with one word list and a
/// language (ADR 0010). Stored in `contexts.json`; there is always at least one.
public struct RecordingContext: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    /// The language its new recordings take.
    public var language: SpokenLanguage
    /// Its word list, shared by its recordings.
    public var terms: [WordListTerm]
    /// Word suggestions for the list that a person ignored (ADR 0010 section 5).
    public var dismissed: [String]

    public init(
        id: UUID = UUID(), name: String, language: SpokenLanguage = .nl, terms: [WordListTerm] = [],
        dismissed: [String] = []
    ) {
        self.id = id
        self.name = name
        self.language = language
        self.terms = terms
        self.dismissed = dismissed
    }

    enum CodingKeys: String, CodingKey { case id, name, language, terms, dismissed }

    /// Everything but the id and the name may be missing (the format may grow).
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        language = try c.decodeIfPresent(SpokenLanguage.self, forKey: .language) ?? .nl
        terms = try c.decodeIfPresent([WordListTerm].self, forKey: .terms) ?? []
        dismissed = try c.decodeIfPresent([String].self, forKey: .dismissed) ?? []
    }
}

/// Thrown by ``RecordingStore/contexts(defaultName:)`` when the contexts are known (migrated
/// from `word-lists.json`, or a new "Algemeen") but `contexts.json` could not be saved.
/// `contexts` is the result, for the app to use in memory; `word-lists.json` stays where it is.
public struct ContextsNotSaved: Error {
    public let contexts: [RecordingContext]
    public let underlying: any Error
}

/// `contexts.json`: the contexts in their order, and whether this file was written by the
/// migration from `word-lists.json`.
struct ContextsFile: Codable {
    var contexts: [RecordingContext]
    /// `"word-lists.json"` when the migration wrote this file. A file with it, found next to a
    /// `word-lists.json`, means the app stopped between saving it and renaming the old file.
    var migratedFrom: String?
}

extension RecordingStore {
    static let migratedFrom = "word-lists.json"

    /// `<base>/contexts.json`, next to `Recordings/`.
    nonisolated var contextsURL: URL {
        root.deletingLastPathComponent().appendingPathComponent("contexts.json")
    }

    private nonisolated func besideContexts(_ name: String) -> URL {
        root.deletingLastPathComponent().appendingPathComponent(name)
    }

    /// The contexts, in stored order; never empty.
    ///
    /// Migrates `word-lists.json` once (ADR 0010): "Algemeen" (`defaultName`) gets the words of
    /// the lists in use, and each list not in use becomes a context of its own. `contexts.json`
    /// is saved first, and only then is `word-lists.json` renamed `word-lists.migrated.json`.
    /// A `contexts.json` that cannot be read is kept aside as `contexts.damaged.json` (and a
    /// `word-lists.json` that cannot be decoded as `word-lists.damaged.json`), never replacing an
    /// earlier one (`contexts.damaged-2.json`, …). A `word-lists.json` that cannot be read at all
    /// is left in place, unmigrated, for the next launch.
    /// - Throws: ``ContextsNotSaved`` when the result could not be saved, or the error from
    ///   moving a damaged `contexts.json` aside (it is not overwritten).
    public func contexts(defaultName: String) throws -> [RecordingContext] {
        let fm = FileManager.default
        let hasWordLists = fm.fileExists(atPath: wordListsURL.path)
        if fm.fileExists(atPath: contextsURL.path) {
            if let data = try? Data(contentsOf: contextsURL), let file = decodeContexts(data) {
                var contexts = file.contexts
                let empty = contexts.isEmpty
                if empty { contexts = [RecordingContext(name: defaultName)] }
                if hasWordLists && file.migratedFrom == Self.migratedFrom {
                    // Saved by the migration, which stopped before the rename.
                    if empty { try saveOrThrow(contexts, migratedFrom: Self.migratedFrom) }
                    renameWordLists()
                } else if hasWordLists {
                    // Contexts that did not come from this migration: take the lists in too, so
                    // nothing of word-lists.json is lost.
                    // A word-lists.json that can't be read now stays for the next launch.
                    guard let lists = readWordLists() else {
                        if empty { try saveOrThrow(contexts, migratedFrom: nil) }
                        return contexts
                    }
                    contexts[0].terms = WordListTerm.merged([contexts[0].terms, WordList.terms(inUse: lists)])
                    for list in lists where !list.inUse && !contexts.contains(where: { $0.id == list.id }) {
                        contexts.append(RecordingContext(id: list.id, name: list.title, terms: list.terms))
                    }
                    try saveOrThrow(contexts, migratedFrom: Self.migratedFrom)
                    renameWordLists()
                } else if empty {
                    try saveOrThrow(contexts, migratedFrom: nil)
                }
                return contexts
            }
            try keepAside(contextsURL, as: "contexts.damaged")
        }
        // A word-lists.json that can't be read now stays for the next launch, which takes it in.
        guard hasWordLists, let lists = readWordLists() else {
            let contexts = [RecordingContext(name: defaultName)]
            try saveOrThrow(contexts, migratedFrom: nil)
            return contexts
        }
        let contexts = [RecordingContext(name: defaultName, terms: WordList.terms(inUse: lists))]
            + lists.filter { !$0.inUse }.map { RecordingContext(id: $0.id, name: $0.title, terms: $0.terms) }
        try saveOrThrow(contexts, migratedFrom: Self.migratedFrom)
        renameWordLists()
        return contexts
    }

    /// Saves the contexts, in their order (atomically).
    public func saveContexts(_ contexts: [RecordingContext]) throws {
        try writeContexts(contexts, migratedFrom: nil)
    }

    /// A recording's context: its own, else the first (no id, or one that is not a context).
    public nonisolated static func context(
        of recording: Recording, in contexts: [RecordingContext]
    ) -> RecordingContext {
        contexts.first { $0.id == recording.contextId } ?? contexts[0]
    }

    private func decodeContexts(_ data: Data) -> ContextsFile? {
        if let file = try? decoder.decode(ContextsFile.self, from: data) { return file }
        // Never written so, but cheap to read.
        return (try? decoder.decode([RecordingContext].self, from: data)).map { ContextsFile(contexts: $0) }
    }

    private func writeContexts(_ contexts: [RecordingContext], migratedFrom: String?) throws {
        try FileManager.default.createDirectory(
            at: contextsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(ContextsFile(contexts: contexts, migratedFrom: migratedFrom))
        try data.write(to: contextsURL, options: .atomic)
    }

    private func saveOrThrow(_ contexts: [RecordingContext], migratedFrom: String?) throws {
        do {
            try writeContexts(contexts, migratedFrom: migratedFrom)
        } catch {
            throw ContextsNotSaved(contexts: contexts, underlying: error)
        }
    }

    /// `word-lists.json` → `word-lists.migrated.json`, after `contexts.json` was saved by the
    /// migration. If the rename fails, the words are in `contexts.json` already: the next call
    /// finds the file with the marker and tries again (or, after a later save, takes the lists
    /// in once more, which loses nothing).
    private func renameWordLists() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: wordListsURL.path) else { return }
        let migrated = besideContexts("word-lists.migrated.json")
        try? fm.removeItem(at: migrated)
        try? fm.moveItem(at: wordListsURL, to: migrated)
    }
}
