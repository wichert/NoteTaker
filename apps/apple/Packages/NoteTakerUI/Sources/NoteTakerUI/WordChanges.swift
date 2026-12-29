import Foundation
import SttKit

/// Word lists that change (ADR 0010 sections 2 and 5). What a recording gets is its own words
/// and its context's, merged. When that list changes, a recording being made or imported uses
/// the new words from its next utterance; a finished one is searched for them, and what is
/// found becomes suggestions. A recording's own words are searched for at once; a context's
/// when the recording is next opened or moved, or with "Zoeken in alle opnames". Words said in
/// two recordings of a context are suggested for the context's list.
extension AppModel {
    /// "Zoeken in alle opnames" (mockup 9b): how far it is.
    public struct ContextSearch: Equatable, Sendable {
        public let context: UUID
        /// Every finished recording of the context ("4 van 12 opnames doorzocht" counts them all).
        public let ids: [UUID]
        /// Those searched, skipped or already up to date.
        public var done: Int
        /// New suggestions so far.
        public var found: Int
        /// Those still to do.
        var waiting: Set<UUID>

        public var isFinished: Bool { done >= ids.count }
    }

    /// A word to put on a context's list: written in recordings of the context (ADR 0010
    /// section 5).
    public struct WordSuggestion: Identifiable, Hashable, Sendable {
        public var id: String { text }
        public let text: String
        /// The other spellings it had in those recordings.
        public let alternatives: [String]
        /// In how many of the context's recordings it is said.
        public let recordings: Int
        public let context: UUID
    }

    /// A word counts for a context once it is said in this many of its recordings (D16).
    nonisolated static let contextSuggestionMinRecordings = 2

    // MARK: The list changes

    /// Called after every change that can alter the words a recording uses: its own words, its
    /// context's (`contextList`), or which context it is in. A recording being made, finished or
    /// imported takes the new list for what it transcribes from now on. A finished one is
    /// searched for the new words, but for a change of its context's list only if it is the one
    /// shown (the others are brought up to date when they are opened).
    func mergedListChanged(for ids: [UUID], contextList: Bool = false) {
        for id in ids {
            guard let r = recording(id) else { continue }
            if active?.id == id || finishing[id] != nil {
                pushVocabulary(id)
            } else if let feed = feeds[id] {
                feed.set(merged(for: r))
            } else if r.state == .ready, !contextList || selection == id, !isUpToDate(r) {
                bringUpToDate(id)
            }
        }
    }

    /// Gives the recording being made (or finished) its list as it is now. In order, so the
    /// last change wins.
    func pushVocabulary(_ id: UUID) {
        let previous = pushingVocabulary
        pushingVocabulary = Task { [weak self] in
            await previous?.value
            guard let self, let r = recording(id) else { return }
            let words = merged(for: r)
            if active?.id == id, let session {
                await session.setVocabulary(words)
            } else if let session = finishing[id] {
                await session.setVocabulary(words)
            }
        }
    }

    /// Whether the transcript has been searched for every word the recording has now (and the
    /// words added while it was made, before they were used).
    public func isUpToDate(_ r: Recording) -> Bool {
        WordListTerm.added(from: r.applied ?? [], to: merged(for: r)).isEmpty && (r.midway ?? []).isEmpty
    }

    /// Searches a finished recording for the words it is not up to date with, before other
    /// recordings waiting: the one opened, or whose own words just changed. Without the
    /// language model (D13).
    public func bringUpToDate(_ id: UUID) {
        guard showsSuggestions, let r = recording(id), r.state == .ready, r.isDamaged != true,
              !missingSound.contains(id) else { return }
        if suggesting == id {
            // Being searched: again after, if it misses words (D41).
            if let snapshot = searchSnapshot, snapshot.id == id,
               !WordListTerm.added(from: snapshot.merged, to: merged(for: r)).isEmpty {
                rerun.insert(id)
            }
            return
        }
        queueSuggestions(id, first: true)
    }

    /// Puts a recording in the suggestions' queue: `first`, right after the one being searched
    /// (D40), also when it waits further back already ("Zoeken in alle opnames"); else at the
    /// end, unless it waits already.
    func queueSuggestions(_ id: UUID, first: Bool) {
        let running = suggesting != nil && suggestionQueue.first == suggesting
        if first {
            if running && suggestionQueue.first == id { return }
            suggestionQueue.removeAll { $0 == id }
            suggestionQueue.insert(id, at: running ? 1 : 0)
        } else if !suggestionQueue.contains(id) {
            suggestionQueue.append(id)
        }
        wakeWorker()
    }

    /// A recording left the suggestions' queue, for whatever reason: it counts as done for
    /// "Zoeken in alle opnames" (D38).
    func suggestionLeft(_ id: UUID) {
        guard var search = contextSearch, search.waiting.remove(id) != nil else { return }
        search.done += 1
        contextSearch = search
    }

    /// After a search: the transcript is up to date with `snapshot` (not the list as it is now),
    /// the words added while it was made are done, and its spoken words are counted again. A
    /// word added meanwhile is searched for next (D41).
    func searched(_ id: UUID, snapshot: [WordListTerm], found: Int) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].isDamaged != true else { return }
        let applied = snapshot.isEmpty ? nil : snapshot
        let spoken = spokenWords(recordings[i])
        if recordings[i].applied != applied || recordings[i].midway != nil || recordings[i].spoken != spoken {
            recordings[i].applied = applied
            recordings[i].midway = nil
            recordings[i].spoken = spoken
            updateStored(id) {
                $0.applied = applied
                $0.midway = nil
                $0.spoken = spoken
            }
        }
        if !WordListTerm.added(from: snapshot, to: merged(for: recordings[i])).isEmpty { rerun.insert(id) }
        if var search = contextSearch, search.ids.contains(id) {
            search.found += found
            contextSearch = search
        }
    }

    // MARK: Zoeken in alle opnames

    /// Searches every finished recording of the context for the words it is not up to date
    /// with, one after another behind the work already waiting (D38). Those up to date count as
    /// done at once.
    public func searchAll(in context: UUID) {
        guard showsSuggestions, self.context(context) != nil else { return }
        let ready = recordings(in: context).filter { $0.state == .ready && $0.isDamaged != true }
        // One whose sound isn't here yet is searched when it comes.
        let stale = ready.filter { !isUpToDate($0) && !missingSound.contains($0.id) }.map(\.id)
        contextSearch = ContextSearch(
            context: context, ids: ready.map(\.id), done: ready.count - stale.count, found: 0, waiting: Set(stale))
        for id in stale { queueSuggestions(id, first: false) }
    }

    /// Stops "Zoeken in alle opnames": what it has not searched yet stays out of date (and is
    /// brought up to date when opened).
    public func stopSearchAll() {
        guard let search = contextSearch else { return }
        // The one being searched leaves the queue when its search has stopped. Those that also
        // wait for the language model (just made) stay, and so does a search that asks it.
        suggestionQueue.removeAll { search.waiting.contains($0) && $0 != suggesting && !modelSearch.contains($0) }
        if let running = suggesting, search.waiting.contains(running), current?.id == running, !searchAsksModel {
            current?.task.cancel()
        }
        contextSearch = nil
    }

    /// How many of the context's words some finished recording of it has not been searched for
    /// (D38): then "Zoeken in alle opnames" stands out.
    public func newWords(in context: UUID) -> Int {
        guard let c = self.context(context) else { return 0 }
        let texts = Set(c.terms.map(\.text))
        var new: Set<String> = []
        for r in recordings(in: context) where r.state == .ready && r.isDamaged != true {
            for term in WordListTerm.added(from: r.applied ?? [], to: merged(for: r)) where texts.contains(term.text) {
                new.insert(term.text)
            }
        }
        return new.count
    }

    // MARK: Suggestions from word lists

    /// Takes over every suggestion from the word lists and documents, not the language model's
    /// (mockup 11). One undo step.
    public func acceptWordListSuggestions(_ id: UUID, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Alles overnemen", bundle: .module)) {
            Suggestions.acceptAll($0, kind: .wordList)
        }
        updateSpoken(id)
    }

    /// Where a word of the recording's merged list comes from, for its suggestions' cards: a
    /// document, the recording's own words, or its context's list.
    func suggestionSource(for r: Recording) -> (WordListTerm) -> SuggestionSource {
        let own = Set((r.words ?? []).map(\.text))
        let context = context(of: r).id
        return { term in
            if let document = term.source { return .document(document) }
            return own.contains(term.text) ? .recording : .context(context)
        }
    }

    // MARK: Spoken words and the context's suggestions

    /// Counts the recording's words again that are written in its transcript (D15), with
    /// `adding` (a fix's word) as one more to look for.
    func updateSpoken(_ id: UUID, adding extra: [WordListTerm] = []) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].isDamaged != true else { return }
        let spoken = spokenWords(recordings[i], adding: extra)
        guard recordings[i].spoken != spoken else { return }
        recordings[i].spoken = spoken
        updateStored(id) { $0.spoken = spoken }
    }

    /// The words said in a recording (ADR 0010 section 5): those counted before, its own words
    /// and `extra`, that its transcript has as written, less its context's words. Nil for none
    /// (left out of recording.json), or without a transcript in memory (what was counted stays).
    func spokenWords(_ r: Recording, adding extra: [WordListTerm] = []) -> [WordListTerm]? {
        guard let transcript = transcripts[r.id] else { return r.spoken }
        let onList = Set(context(of: r).terms.map(\.text))
        let candidates = WordListTerm.merged([r.spoken ?? [], r.words ?? [], extra]).filter { !onList.contains($0.text) }
        let written = Suggestions.written(candidates.map(\.text), in: transcript)
        let spoken = zip(candidates, written).filter(\.1).map(\.0)
        return spoken.isEmpty ? nil : spoken
    }

    /// Words said in two or more recordings of the context, not on its list and not ignored
    /// (D16); the most said first.
    public func wordSuggestions(for context: UUID) -> [WordSuggestion] {
        guard let c = self.context(context) else { return [] }
        let onList = Set(c.terms.map(\.text))
        let dismissed = Set(c.dismissed)
        var order: [String] = []
        var count: [String: Int] = [:]
        var alternatives: [String: [String]] = [:]
        // A private recording's words don't leave through its context's list (ADR 0012).
        for r in recordings(in: context) where r.isDamaged != true && !isPrivateInSyncedContext(r) {
            for term in WordListTerm.merged([r.spoken ?? []])
            where !onList.contains(term.text) && !dismissed.contains(term.text) {
                if count[term.text] == nil { order.append(term.text) }
                count[term.text, default: 0] += 1
                alternatives[term.text, default: []] += term.alternatives
            }
        }
        return order
            .filter { count[$0, default: 0] >= Self.contextSuggestionMinRecordings }
            .map {
                WordSuggestion(
                    text: $0, alternatives: Self.cleaned(alternatives[$0] ?? []), recordings: count[$0, default: 0],
                    context: context)
            }
            .sorted { $0.recordings > $1.recordings }
    }

    /// The context's word suggestions that this recording says, for next to its suggestions.
    public func wordSuggestions(after recording: UUID) -> [WordSuggestion] {
        guard let r = self.recording(recording), r.isDamaged != true else { return [] }
        let said = Set((r.spoken ?? []).map(\.text))
        return wordSuggestions(for: context(of: r).id).filter { said.contains($0.text) }
    }

    /// "Toevoegen": the word goes on the context's list, with its other spellings.
    public func addWordSuggestion(_ suggestion: WordSuggestion, undo: UndoManager? = nil) {
        addWord(suggestion.text, alternatives: suggestion.alternatives, to: .context(suggestion.context), undo: undo)
    }

    /// "Negeren": the word is not suggested for this context again.
    public func dismissWordSuggestion(_ suggestion: WordSuggestion, undo: UndoManager? = nil) {
        changeContext(suggestion.context, undo: undo, action: String(localized: "Woord negeren", bundle: .module)) {
            if !$0.dismissed.contains(suggestion.text) { $0.dismissed.append(suggestion.text) }
        }
    }
}
