import Foundation
import SttKit

/// Contexts (ADR 0010): groups of recordings with a word list and a language. New recordings and
/// imports go into the current context and get its words and language; a recording can also have
/// words of its own. Changes are saved at once and can be undone (deleting a context cannot: its
/// recordings go to the Trash).
extension AppModel {
    /// Whose word list a word goes on: a context's, a recording's own, or the words of a recording
    /// still being prepared (``PrepareDraft``, by its id; no undo, nothing saved).
    public enum WordTarget: Hashable, Sendable {
        case context(UUID)
        case recording(UUID)
        case draft(UUID)
    }

    static let lastContextKey = "LastContext"
    static let useCalendarKey = "UseCalendar"

    public func context(_ id: UUID) -> RecordingContext? { RecordingStore.context(id, in: contexts) }

    /// The context a recording is shown in: its own, else the first (D18).
    public func context(of recording: Recording) -> RecordingContext {
        guard !contexts.isEmpty else { return Self.placeholderContext }
        return RecordingStore.context(of: recording, in: contexts)
    }

    /// The recordings shown in a context, newest first.
    public func recordings(in context: UUID) -> [Recording] {
        recordings.filter { self.context(of: $0).id == context }
    }

    /// The contexts as the sidebar lists them (D17): those with recordings first, the one with the
    /// newest recording on top; then those without, by name.
    public var sidebarContexts: [RecordingContext] {
        var newest: [UUID: Date] = [:]
        for r in recordings {
            let id = context(of: r).id
            newest[id] = max(newest[id] ?? .distantPast, r.createdAt)
        }
        let used = contexts.filter { newest[$0.id] != nil }.sorted { newest[$0.id]! > newest[$1.id]! }
        let unused = contexts.filter { newest[$0.id] == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return used + unused
    }

    /// Where a new recording or import goes (D20): the context chosen in the sidebar, or that of
    /// the chosen recording, or the one used last, or the first.
    public var currentContext: RecordingContext {
        if let id = selection {
            if let c = context(id) { return c }
            if let r = recording(id) { return context(of: r) }
        }
        if let last = defaults.string(forKey: Self.lastContextKey).flatMap(UUID.init(uuidString:)),
           let c = context(last) {
            return c
        }
        return contexts.first ?? Self.placeholderContext
    }

    /// A recording's own words and its context's together: what it is transcribed with. When its
    /// context isn't here, only its own: those of the first, where it is shown, aren't meant.
    public func merged(for recording: Recording) -> [WordListTerm] {
        let known = recording.contextId == nil ? contexts.first : RecordingStore.knownContext(of: recording, in: contexts)
        return WordListTerm.merged([recording.words ?? [], known?.terms ?? []])
    }

    /// Before ``start()`` there are no contexts yet; this stands in.
    static let placeholderContext = RecordingContext(
        id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
        name: String(localized: "Algemeen", bundle: .module))

    // MARK: Contexts

    /// Adds an empty context, named `name` (else "Nieuwe context"), and selects it unless `select`
    /// is false. Undone by removing it, as long as nothing was recorded in it.
    @discardableResult
    public func newContext(named name: String? = nil, select: Bool = true, undo: UndoManager? = nil) -> UUID {
        let typed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let context = RecordingContext(name: typed.isEmpty ? String(localized: "Nieuwe context", bundle: .module) : typed)
        insertContext(context, at: contexts.count, undo: undo, action: String(localized: "Nieuwe context", bundle: .module))
        if select { selection = context.id }
        return context.id
    }

    private func insertContext(_ context: RecordingContext, at index: Int, undo: UndoManager?, action: String) {
        guard self.context(context.id) == nil else { return }
        var all = contexts, context = context
        context.edited()
        all.insert(context, at: min(index, all.count))
        setContexts(all)
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.removeEmptyContext(context.id, undo: undo, action: action) }
        }
        undo?.setActionName(action)
    }

    /// The undo of ``newContext(select:undo:)``: only a context nothing was recorded in and with no
    /// words (a document's come without an undo step), never the last one, and not while
    /// documents are still being read for it.
    private func removeEmptyContext(_ id: UUID, undo: UndoManager?, action: String) {
        guard let i = contexts.firstIndex(where: { $0.id == id }), contexts.count > 1, contexts[i].terms.isEmpty,
              !documents.contains(where: {
                  $0.targets.contains(.context(id)) && ($0.state == .reading || $0.searchingMore)
              }),
              !recordings.contains(where: { context(of: $0).id == id }) else { return }
        let removed = contexts[i]
        var all = contexts
        all.remove(at: i)
        if selection == id { selection = nil }
        setContexts(all, deleted: [id])
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.insertContext(removed, at: i, undo: undo, action: action) }
        }
        undo?.setActionName(action)
    }

    public func renameContext(_ id: UUID, to name: String, undo: UndoManager? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        changeContext(id, undo: undo, action: String(localized: "Naam wijzigen", bundle: .module)) { $0.name = name }
    }

    /// The language of the context's new recordings; those made before keep theirs.
    public func setLanguage(_ language: SpokenLanguage, of id: UUID, undo: UndoManager? = nil) {
        changeContext(id, undo: undo, action: String(localized: "Taal wijzigen", bundle: .module)) {
            $0.language = language
        }
    }

    /// A context can be deleted unless something is being recorded in it.
    public func canDeleteContext(_ id: UUID) -> Bool {
        guard context(id) != nil else { return false }
        guard let active, let r = recording(active.id) else { return true }
        return context(of: r).id != id
    }

    /// Deletes a context and moves its recordings to the Trash (an import in it is stopped
    /// first). Not undoable. Without contexts left, there is an empty "Algemeen" again.
    public func deleteContext(_ id: UUID) async {
        guard canDeleteContext(id) else { return }
        for r in recordings(in: id) { await delete(r.id) }
        targetDeleted(.context(id))
        var all = contexts.filter { $0.id != id }
        if all.isEmpty { all = [RecordingContext(name: String(localized: "Algemeen", bundle: .module))] }
        if selection == id { selection = nil }
        setContexts(all, deleted: [id])
    }

    /// Puts a recording in another context, also while it is recorded or imported. One undo step.
    /// When that takes it out of iCloud, the person is asked first (``confirmPrivate``).
    public func moveRecording(_ id: UUID, to context: UUID, undo: UndoManager? = nil) {
        if let r = recording(id), self.context(context) != nil, leavesICloud(r, movedTo: context) {
            confirmPrivate = .move(id, to: context)
            moveUndo = undo
        } else {
            move(id, to: context, undo: undo)
        }
    }

    func move(_ id: UUID, to context: UUID, undo: UndoManager?) {
        guard self.context(context) != nil else { return }
        setContextId(id, to: context, undo: undo, action: String(localized: "Naar een andere context", bundle: .module))
    }

    /// Also the undo of a move: that does nothing once the context moved out of is deleted, so the
    /// recording isn't sent to a context that is gone.
    private func setContextId(_ id: UUID, to context: UUID?, undo: UndoManager?, action: String) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].isDamaged != true,
              recordings[i].contextId != context, context.map({ self.context($0) != nil }) ?? true
        else { return }
        let old = recordings[i].contextId
        edited(id) { $0.contextId = context }
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                // Also a move taken back is asked first when that takes it out of iCloud.
                if let old {
                    model.moveRecording(id, to: old, undo: undo)
                } else {
                    model.setContextId(id, to: nil, undo: undo, action: action)
                }
            }
        }
        undo?.setActionName(action)
        mergedListChanged(for: [id])
    }

    // MARK: Words

    /// The words on a context's list, or a recording's own (also one being prepared).
    public func words(of target: WordTarget) -> [WordListTerm] {
        switch target {
        case .context(let id): context(id)?.terms ?? []
        case .recording(let id): recording(id)?.words ?? []
        case .draft(let id): draft(id)?.words ?? []
        }
    }

    /// Adds a word, with other ways it is written or said (`alternatives`). A word that is already
    /// on the list gets the alternatives added instead. Returns the word's id.
    @discardableResult
    public func addWord(
        _ text: String, alternatives: [String] = [], source: String? = nil, to target: WordTarget,
        undo: UndoManager? = nil
    ) -> UUID? {
        addWords([WordListTerm(text: text, alternatives: alternatives, source: source)], to: target, undo: undo).first
    }

    /// Adds words in one go (D42): one save, one undo step, one change of the list in use. A word
    /// already on the list gets the new alternatives instead. Returns the ids of the words added
    /// or added to, in order.
    ///
    /// Every way onto a list comes through here, so a new word gets its date here (`now`); one
    /// that was on a list already (a prepared recording's) keeps the one it has.
    @discardableResult
    public func addWords(
        _ terms: [WordListTerm], to target: WordTarget, undo: UndoManager? = nil, now: Date = .now
    ) -> [UUID] {
        guard exists(target) else { return [] }
        var list = words(of: target)
        var ids: [UUID] = []
        for term in terms {
            let text = term.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let alternatives = Self.cleaned(term.alternatives).filter { $0 != text }
            if let i = list.firstIndex(where: { $0.text == text }) {
                list[i].alternatives += alternatives.filter { !list[i].alternatives.contains($0) }
                ids.append(list[i].id)
            } else {
                // Words copied from another list keep their id, unless this list has it already.
                let id = list.contains { $0.id == term.id } ? UUID() : term.id
                let added = WordListTerm(
                    id: id, text: text, alternatives: alternatives, source: term.source, added: term.added ?? now)
                list.append(added)
                ids.append(added.id)
            }
        }
        let action = terms.count == 1
            ? String(localized: "Woord toevoegen", bundle: .module)
            : String(localized: "Woorden toevoegen", bundle: .module)
        setWords(list, of: target, undo: undo, action: action)
        return ids
    }

    /// Changes how a word is written and its alternatives. An empty text removes the word.
    public func updateWord(
        _ termId: UUID, in target: WordTarget, text: String, alternatives: [String], undo: UndoManager? = nil
    ) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return removeWords([termId], from: target, undo: undo) }
        var list = words(of: target)
        guard let i = list.firstIndex(where: { $0.id == termId }) else { return }
        list[i].text = text
        list[i].alternatives = Self.cleaned(alternatives).filter { $0 != text }
        setWords(list, of: target, undo: undo, action: String(localized: "Woord wijzigen", bundle: .module))
    }

    public func removeWords(_ termIds: Set<UUID>, from target: WordTarget, undo: UndoManager? = nil) {
        removeWords(
            termIds, from: target, undo: undo,
            action: termIds.count == 1
                ? String(localized: "Woord verwijderen", bundle: .module)
                : String(localized: "Woorden verwijderen", bundle: .module))
    }

    /// As ``removeWords(_:from:undo:)``, with the undo step called `action`.
    func removeWords(_ termIds: Set<UUID>, from target: WordTarget, undo: UndoManager?, action: String) {
        let list = words(of: target).filter { !termIds.contains($0.id) }
        setWords(list, of: target, undo: undo, action: action)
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

    private func exists(_ target: WordTarget) -> Bool {
        switch target {
        case .context(let id): context(id) != nil
        case .recording(let id): recording(id).map { $0.isDamaged != true } ?? false
        case .draft(let id): draft(id) != nil
        }
    }

    /// Shows a list at once, saves it in order, registers the way back, and passes the change on
    /// to the recordings that use it.
    private func setWords(_ list: [WordListTerm], of target: WordTarget, undo: UndoManager?, action: String) {
        switch target {
        case .context(let id):
            changeContext(id, undo: undo, action: action) { $0.terms = list }
        case .recording(let id):
            guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].isDamaged != true else { return }
            let old = recordings[i].words ?? []
            guard old != list else { return }
            // Left out of recording.json when empty.
            let words = list.isEmpty ? nil : list
            edited(id) { $0.words = words }
            // Undone against the list as it is by then: words added meanwhile (a document's) stay.
            let change = WordListChange(from: old, to: list)
            undo?.registerUndo(withTarget: self) { model in
                MainActor.assumeIsolated {
                    model.setWords(change.reverted(model.words(of: target)), of: target, undo: undo, action: action)
                }
            }
            undo?.setActionName(action)
            mergedListChanged(for: [id])
        case .draft(let id):
            // Not saved and not undone: nothing is recorded yet.
            setDraftWords(list, of: id)
        }
    }

    /// Changes one context, saves the contexts, and registers the way back: an undo takes back
    /// this change, if the context still exists (D19), and keeps what changed meanwhile without
    /// an undo step (a document's words).
    func changeContext(_ id: UUID, undo: UndoManager?, action: String, _ change: (inout RecordingContext) -> Void) {
        // Also by the id of one that was merged into it: a document may still be read for that.
        guard var context = context(id) else { return }
        change(&context)
        replaceContext(context, undo: undo, action: action)
    }

    private func replaceContext(_ context: RecordingContext, undo: UndoManager?, action: String) {
        guard let i = contexts.firstIndex(where: { $0.id == context.id }), contexts[i] != context else { return }
        let old = contexts[i]
        var all = contexts
        all[i] = context
        all[i].edited()
        setContexts(all)
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.revertContext(from: old, to: context, undo: undo, action: action) }
        }
        undo?.setActionName(action)
        if old.terms != context.terms {
            mergedListChanged(for: recordings(in: context.id).map(\.id), contextList: true)
        }
    }

    /// Takes back the change from `old` to `new` in the context as it is now: only the fields that
    /// change touched, and of its words and ignored words only those it added, removed or changed.
    private func revertContext(from old: RecordingContext, to new: RecordingContext, undo: UndoManager?, action: String) {
        guard var context = context(old.id) else { return }
        if old.name != new.name { context.name = old.name }
        if old.language != new.language { context.language = old.language }
        if old.terms != new.terms {
            context.terms = WordListChange(from: old.terms, to: new.terms).reverted(context.terms)
        }
        if old.dismissed != new.dismissed {
            let added = Set(new.dismissed).subtracting(old.dismissed)
            context.dismissed.removeAll { added.contains($0) }
            for text in old.dismissed where !new.dismissed.contains(text) && !context.dismissed.contains(text) {
                context.dismissed.append(text)
            }
        }
        replaceContext(context, undo: undo, action: action)
    }

    /// Shows the contexts at once and saves them in order. Not when the library's contexts could
    /// not be read at launch: then nothing is saved over them, and the change is said not to be
    /// saved.
    /// `deleted`: those a person deleted, for the other devices.
    func setContexts(_ all: [RecordingContext], deleted: [UUID] = []) {
        let keptHere = Set(contexts.filter { deleted.contains($0.id) && $0.sync != true }.map(\.id))
        contexts = all
        guard contextsWritable else {
            saveFailed(CancellationError())
            return
        }
        saveContexts(all, deleted: deleted, keptHere: keptHere)
        syncSoon()
    }

    @discardableResult
    func saveContexts(
        _ all: [RecordingContext], deleted: [UUID] = [], keptHere: Set<UUID> = []
    ) -> Task<Void, any Error> {
        let store = store, previous = savingContexts
        let task = Task {
            await previous?.value
            try await store.saveContexts(all, deleted: deleted, keptHere: keptHere)
        }
        savingContexts = Task { [weak self] in
            do { try await task.value } catch { self?.saveFailed(error) }
        }
        return task
    }

    /// A person's change of a recording's own fields: shown at once, saved in order, and with the
    /// time of the edit, for sync (ADR 0012).
    func edited(_ id: UUID, _ change: @escaping @Sendable (inout Recording) -> Void) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        change(&recordings[i])
        recordings[i].edited()
        let at = recordings[i].editedAt
        updateStored(id) {
            change(&$0)
            $0.editedAt = at
        }
    }

    /// Changes `recording.json` as it is on disk (in the order changes are made); a missing or
    /// damaged file is left alone.
    func updateStored(_ id: UUID, _ change: @escaping @Sendable (inout Recording) -> Void) {
        storeUpdates += 1
        let store = store
        inOrder { try await store.update(id, change) }
        syncSoon()
    }
}

/// One change to a word list, to take back from the list as it is by then (D19): words added,
/// removed or changed meanwhile without an undo step (a document's) are kept.
struct WordListChange {
    /// Words the change added.
    var added: Set<UUID>
    /// Words the change removed, with their places in the list before it.
    var removed: [(index: Int, term: WordListTerm)]
    /// Words the change wrote differently, as they were before it.
    var changed: [UUID: WordListTerm]

    init(from old: [WordListTerm], to new: [WordListTerm]) {
        let after = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let before = Set(old.map(\.id))
        added = Set(new.map(\.id)).subtracting(before)
        removed = old.enumerated().filter { after[$0.element.id] == nil }.map { (index: $0.offset, term: $0.element) }
        changed = [:]
        for term in old {
            if let now = after[term.id], now != term { changed[term.id] = term }
        }
    }

    /// `list` without this change.
    func reverted(_ list: [WordListTerm]) -> [WordListTerm] {
        var out = list.filter { !added.contains($0.id) }.map { changed[$0.id] ?? $0 }
        for (index, term) in removed where !out.contains(where: { $0.id == term.id || $0.text == term.text }) {
            out.insert(term, at: min(index, out.count))
        }
        return out
    }
}
