import Foundation
import SttKit

/// Word lists: names and jargon that occur in the user's recordings. Every list that is in use
/// applies to new recordings and imports. Changes are saved at once and can be undone.
extension AppModel {
    /// The words new recordings and imports get: every list in use, together.
    public var wordListInUse: [WordListTerm] { WordList.terms(inUse: wordLists) }

    public func wordList(_ id: UUID) -> WordList? { wordLists.first { $0.id == id } }

    /// Adds an empty list, and selects it unless `select` is false.
    @discardableResult
    public func newWordList(select: Bool = true, undo: UndoManager? = nil) -> UUID {
        let list = WordList(title: String(localized: "Nieuwe woordenlijst", bundle: .module))
        setWordLists(wordLists + [list], undo: undo, action: String(localized: "Nieuwe woordenlijst", bundle: .module))
        if select { selection = list.id }
        return list.id
    }

    public func deleteWordList(_ id: UUID, undo: UndoManager? = nil) {
        guard wordList(id) != nil else { return }
        if selection == id { selection = nil }
        setWordLists(
            wordLists.filter { $0.id != id }, undo: undo,
            action: String(localized: "Woordenlijst verwijderen", bundle: .module))
    }

    public func renameWordList(_ id: UUID, to title: String, undo: UndoManager? = nil) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        changeWordList(id, undo: undo, action: String(localized: "Naam wijzigen", bundle: .module)) { $0.title = title }
    }

    public func setWordList(_ id: UUID, inUse: Bool, undo: UndoManager? = nil) {
        changeWordList(
            id, undo: undo,
            action: inUse
                ? String(localized: "Woordenlijst gebruiken", bundle: .module)
                : String(localized: "Woordenlijst niet gebruiken", bundle: .module)
        ) { $0.inUse = inUse }
    }

    /// Adds a word, with other ways it is written or said (`alternatives`). A word that is already
    /// on the list gets the alternatives added instead. Returns the word's id.
    @discardableResult
    public func addWord(
        _ text: String, alternatives: [String] = [], to id: UUID, undo: UndoManager? = nil
    ) -> UUID? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let alternatives = Self.cleaned(alternatives).filter { $0 != text }
        guard !text.isEmpty, let list = wordList(id) else { return nil }
        if let existing = list.terms.first(where: { $0.text == text }) {
            changeWordList(id, undo: undo, action: String(localized: "Woord toevoegen", bundle: .module)) { list in
                guard let i = list.terms.firstIndex(where: { $0.id == existing.id }) else { return }
                list.terms[i].alternatives += alternatives.filter { !list.terms[i].alternatives.contains($0) }
            }
            return existing.id
        }
        let term = WordListTerm(text: text, alternatives: alternatives)
        changeWordList(id, undo: undo, action: String(localized: "Woord toevoegen", bundle: .module)) {
            $0.terms.append(term)
        }
        return term.id
    }

    /// Changes how a word is written and its alternatives. An empty text removes the word.
    public func updateWord(
        _ termId: UUID, in id: UUID, text: String, alternatives: [String], undo: UndoManager? = nil
    ) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return removeWords([termId], from: id, undo: undo) }
        let alternatives = Self.cleaned(alternatives).filter { $0 != text }
        changeWordList(id, undo: undo, action: String(localized: "Woord wijzigen", bundle: .module)) { list in
            guard let i = list.terms.firstIndex(where: { $0.id == termId }) else { return }
            list.terms[i].text = text
            list.terms[i].alternatives = alternatives
        }
    }

    public func removeWords(_ termIds: Set<UUID>, from id: UUID, undo: UndoManager? = nil) {
        changeWordList(
            id, undo: undo,
            action: termIds.count == 1
                ? String(localized: "Woord verwijderen", bundle: .module)
                : String(localized: "Woorden verwijderen", bundle: .module)
        ) { $0.terms.removeAll { termIds.contains($0.id) } }
    }

    /// "Fluid Audio, fluid audio" → the alternatives, each once.
    nonisolated public static func alternatives(from text: String) -> [String] {
        cleaned(text.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "|" }).map(String.init))
    }

    nonisolated static func cleaned(_ texts: [String]) -> [String] {
        var out: [String] = []
        for t in texts.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !t.isEmpty && !out.contains(t) {
            out.append(t)
        }
        return out
    }

    private func changeWordList(_ id: UUID, undo: UndoManager?, action: String, _ change: (inout WordList) -> Void) {
        guard let i = wordLists.firstIndex(where: { $0.id == id }) else { return }
        var lists = wordLists
        change(&lists[i])
        guard lists != wordLists else { return }
        setWordLists(lists, undo: undo, action: action)
    }

    /// Shows `lists` at once, saves them in order, and registers the way back.
    private func setWordLists(_ lists: [WordList], undo: UndoManager?, action: String) {
        let old = wordLists
        wordLists = lists
        let store = store, previous = savingWordLists
        savingWordLists = Task { [weak self] in
            await previous?.value
            do {
                try await store.saveWordLists(lists)
            } catch {
                self?.saveFailed(error)
            }
        }
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.setWordLists(old, undo: undo, action: action) }
        }
        undo?.setActionName(action)
    }
}
