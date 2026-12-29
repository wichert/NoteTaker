import Foundation

/// The part of a recording its devices share (ADR 0012 section 2). The rest stays where it is:
/// the state, the files, and the merged word list, which may come from a private context.
struct SharedRecording: Codable, Sendable, Equatable {
    var title: String
    var createdAt: Date
    var importedAt: Date
    var duration: Double
    var originalFileName: String
    var wordCount: Int
    var source: Recording.Source?
    var contextId: UUID?
    var language: SpokenLanguage?
    var words: [WordListTerm]?
    var spoken: [WordListTerm]?
    var sync: Bool?
    var device: RecordingDevice?
    var recorded: [RecordedStretch]?
    var suggested: Bool?

    init(_ r: Recording) {
        title = r.title
        createdAt = r.createdAt
        importedAt = r.importedAt
        duration = r.duration
        originalFileName = r.originalFileName
        wordCount = r.wordCount
        source = r.source
        contextId = r.contextId
        language = r.language
        words = r.words
        spoken = r.spoken
        sync = r.sync
        device = r.device
        recorded = r.recorded
        suggested = r.suggested
    }

    func write(to r: inout Recording) {
        r.title = title
        r.createdAt = createdAt
        r.importedAt = importedAt
        r.duration = duration
        r.originalFileName = originalFileName
        r.wordCount = wordCount
        r.source = source
        r.contextId = contextId
        r.language = language
        r.words = words
        r.spoken = spoken
        r.sync = sync
        r.device = device
        r.recorded = recorded
        r.suggested = suggested
    }

    /// A recording that came from another device. Its sound is always the compact copy.
    func recording(id: UUID, editedAt: Date?) -> Recording {
        var r = Recording(
            id: id, title: title, createdAt: createdAt, importedAt: importedAt, duration: duration,
            audioFileName: "audio.m4a", originalFileName: originalFileName, state: .ready, failure: nil,
            wordCount: wordCount)
        write(to: &r)
        r.editedAt = editedAt
        return r
    }

    /// Field by field: what one side changed counts, and if both did, the preferred one's.
    static func merged(
        base: SharedRecording?, mine: SharedRecording, theirs: SharedRecording, prefer: MergeSide
    ) -> SharedRecording {
        func pick<T: Equatable>(_ field: KeyPath<SharedRecording, T>) -> T {
            threeWay(base?[keyPath: field], mine[keyPath: field], theirs[keyPath: field], prefer)
        }
        var out = theirs
        out.title = pick(\.title)
        out.createdAt = pick(\.createdAt)
        out.importedAt = pick(\.importedAt)
        out.duration = pick(\.duration)
        out.originalFileName = pick(\.originalFileName)
        out.wordCount = pick(\.wordCount)
        out.source = pick(\.source)
        out.contextId = pick(\.contextId)
        out.language = pick(\.language)
        out.words = WordListTerm.merged(base: base?.words, mine: mine.words, theirs: theirs.words, prefer: prefer)
        out.spoken = WordListTerm.merged(base: base?.spoken, mine: mine.spoken, theirs: theirs.spoken, prefer: prefer)
        out.sync = pick(\.sync)
        out.device = pick(\.device)
        out.recorded = pick(\.recorded)
        out.suggested = mine.suggested == true || theirs.suggested == true ? true : nil
        return out
    }
}

/// The part of a context its devices share.
struct SharedContext: Codable, Sendable, Equatable {
    var name: String
    var language: SpokenLanguage
    var terms: [WordListTerm]
    var dismissed: [String]
    var aliases: [UUID]?

    init(_ c: RecordingContext) {
        name = c.name
        language = c.language
        terms = c.terms
        dismissed = c.dismissed
        aliases = c.aliases
    }

    func write(to c: inout RecordingContext) {
        c.name = name
        c.language = language
        c.terms = terms
        c.dismissed = dismissed
        c.aliases = aliases
    }

    static func merged(
        base: SharedContext?, mine: SharedContext, theirs: SharedContext, prefer: MergeSide
    ) -> SharedContext {
        var out = theirs
        out.name = threeWay(base?.name, mine.name, theirs.name, prefer)
        out.language = threeWay(base?.language, mine.language, theirs.language, prefer)
        out.terms = WordListTerm.merged(base: base?.terms, mine: mine.terms, theirs: theirs.terms, prefer: prefer) ?? []
        out.dismissed = mergedSet(base: base?.dismissed ?? [], mine: mine.dismissed, theirs: theirs.dismissed)
        // Never taken away again: recordings elsewhere may still name them.
        let aliases = mergedSet(base: [], mine: mine.aliases ?? [], theirs: theirs.aliases ?? [])
        out.aliases = aliases.isEmpty ? nil : aliases
        return out
    }
}

/// What one side changed counts; if both did, or there is nothing to compare with, the preferred.
private func threeWay<T: Equatable>(_ base: T?, _ mine: T, _ theirs: T, _ prefer: MergeSide) -> T {
    if mine == theirs || base == mine { return theirs }
    if base == theirs { return mine }
    return prefer == .mine ? mine : theirs
}

/// What both have, or one of them added; what one took away is gone. In their order, then mine.
private func mergedSet<T: Hashable>(base: [T], mine: [T], theirs: [T]) -> [T] {
    let known = Set(base), here = Set(mine), there = Set(theirs)
    return theirs.filter { here.contains($0) || !known.contains($0) }
        + mine.filter { !there.contains($0) && !known.contains($0) }
}

extension WordListTerm {
    /// Three lists per word (by id): a word one side added, removed or changed is; one both
    /// changed is the preferred side's. Then each text once, with the spellings of all. Nil
    /// for no words.
    static func merged(
        base: [WordListTerm]?, mine: [WordListTerm]?, theirs: [WordListTerm]?, prefer: MergeSide
    ) -> [WordListTerm]? {
        func byId(_ list: [WordListTerm]?) -> [UUID: WordListTerm] {
            Dictionary((list ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let old = byId(base), here = byId(mine), there = byId(theirs)
        // Without a base every word that is only on one side was added there.
        let order = (theirs ?? []).map(\.id) + (mine ?? []).map(\.id).filter { there[$0] == nil }
        let words = order.compactMap { id -> WordListTerm? in
            let was = old[id], a = here[id], b = there[id]
            if a == b || a == was { return b }
            if b == was { return a }
            return prefer == .mine ? a : b
        }
        let out = merged([words])
        return out.isEmpty ? nil : out
    }
}

extension Transcript {
    /// As it leaves the device: a suggestion names the document its word came from only when that
    /// name leaves the device anyway, with the recording's own words or its context's. The word
    /// may be from a context that stays here, also one the recording was in before.
    func shared(of recording: Recording, in contexts: [RecordingContext]) -> Transcript {
        guard suggestions.contains(where: { $0.source != nil }) else { return self }
        let context = RecordingStore.knownContext(of: recording, in: contexts)
        var known = Set((recording.words ?? []).compactMap(\.source))
        if let context, context.sync == true { known.formUnion(context.terms.compactMap(\.source)) }
        func plain(_ text: String) -> String { text.trimmingCharacters(in: .punctuationCharacters) }
        let words = Set((context?.terms ?? []).map { plain($0.text) })
        var out = self
        for i in out.suggestions.indices {
            if case .document(let name) = SuggestionSource(label: out.suggestions[i].source), !known.contains(name) {
                out.suggestions[i].source = context.flatMap {
                    words.contains(plain(out.suggestions[i].newText)) ? SuggestionSource.context($0.id).label : nil
                }
            }
        }
        return out
    }

    /// Whether both have the same stretches of speech, so their words can be compared.
    func hasSameSegments(as other: Transcript) -> Bool {
        segments.count == other.segments.count && zip(segments, other.segments).allSatisfy {
            $0.id == $1.id && $0.start == $1.start && $0.end == $1.end
        }
    }
}
