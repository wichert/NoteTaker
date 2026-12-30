import Foundation
import SttKit

/// Preparing a recording, and the words of its documents (ADR 0010 sections 3, 4 and 6;
/// mockups 7, 8 and 11). The sheet "Opname voorbereiden" gathers a recording's context and own
/// words before it starts (a draft); "Woorden en stukken" does the same for a recording that
/// exists. A document's text is read on this Mac and kept only while its words are found: the
/// core's rules give words at once, the on-device model (where it runs) more words later. Only
/// the words are kept, with the document's file name as their `source`.
extension AppModel {
    /// A recording, meeting or import being prepared: its context and its own words so far.
    public struct PrepareDraft: Identifiable, Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case record, meeting
            /// The files chosen, imported once it starts.
            case importing([URL])
        }

        public let id: UUID
        public var kind: Kind
        public var context: UUID
        public var words: [WordListTerm]
    }

    /// What the sheet shows: a draft ("Opname voorbereiden"), or a recording's words and
    /// documents ("Woorden en stukken").
    public enum PrepareRequest: Identifiable, Equatable {
        case draft(PrepareDraft)
        case words(UUID)

        public var id: String {
            switch self {
            case .draft(let draft): "draft-\(draft.id)"
            case .words(let id): "words-\(id)"
            }
        }

        /// Whose words the sheet shows.
        public var target: WordTarget {
            switch self {
            case .draft(let draft): .draft(draft.id)
            case .words(let id): .recording(id)
            }
        }
    }

    public enum DocumentState: Equatable, Sendable {
        /// Its text is being read; no words yet.
        case reading
        /// Its words are on the list (the model may still be looking for more).
        case found
        /// It gave no text: shown as "Kon … niet lezen".
        case failed
    }

    /// A document given in this session, while the app runs: its words can be ticked off one by
    /// one. After a relaunch only the words' `source` is left (``documentNames(of:)``).
    public struct DocumentEntry: Identifiable, Equatable, Sendable {
        public let id: UUID
        /// The file name, or "Uitnodiging: …" for the calendar's event.
        public let name: String
        /// Whose lists its words go on: a draft, a recording or a context, or every recording of
        /// a prepared import (D43). Changed when a draft starts.
        public var targets: [WordTarget]
        public var state: DocumentState
        /// The model is looking for more words.
        public var searchingMore: Bool
        /// Every word found, best first.
        public var found: [WordListTerm]
        /// Words the person unticked: not put back when the model's words come in.
        public var excluded: Set<String>
    }

    /// At most this many words from documents on a recording's own list (D24); for a context,
    /// this many per document. Tunable: measure with `apple-eval … --vocabulary`.
    nonisolated static let maxDocumentWords = 300

    // MARK: The sheet

    /// "Opname voorbereiden" or "Vergadering voorbereiden": a draft in the current context. With
    /// the calendar on, it starts with the words of the event going on (D29, ADR 0011). An
    /// import's sheet doesn't look: its sound was most likely recorded at another time.
    public func prepareRecording(meeting: Bool) {
        let draft = PrepareDraft(id: UUID(), kind: meeting ? .meeting : .record, context: currentContext.id, words: [])
        show(draft)
        addInvitation(to: .draft(draft.id))
    }

    /// "Import voorbereiden": the files are chosen, then the sheet opens.
    public func prepareImport(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        show(PrepareDraft(id: UUID(), kind: .importing(urls), context: currentContext.id, words: []))
    }

    private func show(_ draft: PrepareDraft) {
        cancelPrepared()
        cancelPendingStart()
        prepare = .draft(draft)
    }

    /// The draft with this id: in the sheet, or waiting for the low-space question.
    func draft(_ id: UUID) -> PrepareDraft? {
        if case .draft(let draft) = prepare, draft.id == id { return draft }
        return pendingStart?.id == id ? pendingStart : nil
    }

    func setDraftWords(_ words: [WordListTerm], of id: UUID) {
        if case .draft(var draft) = prepare, draft.id == id {
            draft.words = words
            prepare = .draft(draft)
        } else if var draft = pendingStart, draft.id == id {
            draft.words = words
            pendingStart = draft
        }
    }

    /// The context the prepared recording goes into.
    public func setDraftContext(_ context: UUID) {
        guard case .draft(var draft) = prepare, self.context(context) != nil else { return }
        draft.context = context
        prepare = .draft(draft)
    }

    /// The sheet's primary button: records, records the meeting or imports, in the draft's
    /// context with its words. Documents still being read add their words to the new recordings
    /// (D43). With little room left, the low-space question keeps the draft (D34).
    public func startPrepared() async {
        guard case .draft(let draft) = prepare else { return }
        prepare = nil
        pendingStart = draft
        await start(draft, anyway: false)
    }

    /// Starts a draft. Returns the recordings made.
    @discardableResult
    func start(_ draft: PrepareDraft, anyway: Bool, now: Date = .now) async -> [UUID] {
        let current = self.draft(draft.id) ?? draft
        var made: [UUID] = []
        var adopted = false
        lowSpaceWarning = false
        switch current.kind {
        case .record, .meeting:
            if let id = await makeRecording(
                meeting: current.kind == .meeting, context: current.context, words: current.words, now: now,
                anyway: anyway,
                created: { adopted = true; preparedStart = $0; adopt(draft.id, by: $0) })
            {
                made = [id]
            } else if lowSpaceWarning {
                return []
            }
        case .importing(let urls):
            made = await addImports(urls, context: current.context, words: current.words) {
                adopted = true
                adopt(draft.id, by: $0)
            }
        }
        guard adopted else {
            // Nothing was made (the microphone refused, no room, a failed save): the draft and its
            // documents are kept, and the sheet comes back once the message is closed.
            pendingStart = self.draft(draft.id) ?? current
            messageClosed()
            return []
        }
        finishDraft(draft.id)
        return made
    }

    /// A message about starting was closed: a prepared start that made nothing shows its sheet
    /// again, with the words and documents the person gave.
    public func messageClosed() {
        guard prepare == nil, let draft = pendingStart, !lowSpaceWarning, !microphoneDenied,
              recordingError == nil, otherRecorder == nil else { return }
        pendingStart = nil
        prepare = .draft(draft)
    }

    /// A recording made from a draft: it gets the draft's words as they are now, and documents
    /// still being read add to it too. Synchronous, so no word found meanwhile is lost.
    private func adopt(_ draft: UUID, by recording: UUID) {
        let words = self.words(of: .draft(draft))
        if !words.isEmpty { addWords(words, to: .recording(recording)) }
        for i in documents.indices where documents[i].targets.contains(.draft(draft)) {
            documents[i].targets.append(.recording(recording))
        }
    }

    /// A prepared recording is refused, since another device records (ADR 0012): what was prepared
    /// comes back in the sheet once that message is closed.
    func keepPrepared(of id: UUID, meeting: Bool) {
        guard let r = recording(id) else { return }
        let draft = PrepareDraft(id: UUID(), kind: meeting ? .meeting : .record, context: context(of: r).id, words: r.words ?? [])
        for i in documents.indices where documents[i].targets.contains(.recording(id)) {
            documents[i].targets.append(.draft(draft.id))
        }
        pendingStart = draft
    }

    /// The draft is gone: documents that were only for it stop.
    private func finishDraft(_ id: UUID) {
        if pendingStart?.id == id { pendingStart = nil }
        if case .draft(let draft) = prepare, draft.id == id { prepare = nil }
        for entry in documents where entry.targets.contains(.draft(id)) {
            removeTarget(.draft(id), from: entry.id)
        }
    }

    /// "Annuleren" in the sheet: the draft and its documents are dropped.
    public func cancelPrepared() {
        guard case .draft(let draft) = prepare else { return }
        finishDraft(draft.id)
    }

    /// "Annuleren" in the low-space question after a prepared start.
    public func cancelPendingStart() {
        guard let draft = pendingStart else { return }
        finishDraft(draft.id)
    }

    /// The sheet was closed some other way: documents for a draft that is gone stop.
    public func prepareClosed() {
        var live: Set<UUID> = []
        if case .draft(let draft) = prepare { live.insert(draft.id) }
        if let draft = pendingStart { live.insert(draft.id) }
        for entry in documents {
            for case .draft(let id) in entry.targets where !live.contains(id) { removeTarget(.draft(id), from: entry.id) }
        }
    }

    // MARK: Documents

    /// Reads the documents and puts their words on the target's list (ADR 0010 sections 3 and
    /// 4): the rules' words at once, the model's later. A document that can't be read is named,
    /// and stops nothing.
    public func addDocuments(_ urls: [URL], to target: WordTarget) {
        // Read on this Mac: a link (dropped from a browser or a mail) is not fetched.
        for url in urls where url.isFileURL {
            intake(url.lastPathComponent, to: target) { language in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try await DocumentText.read(url, language: language)
            }
        }
    }

    /// With the calendar on (Settings) and allowed: the event going on now, or starting within 10
    /// minutes, is read like a document called "Uitnodiging: <title>" (ADR 0010 section 6). For
    /// every new recording, a meeting or not, prepared or at once; never for an import.
    public func addInvitation(to target: WordTarget) {
        guard useCalendar, calendar.access == .granted, let event = calendar.currentEvent(at: .now) else { return }
        let text = event.text
        intake(String(localized: "Uitnodiging: \(event.title)", bundle: .module), to: target, first: true) { _ in text }
    }

    /// Whether a document's name is the calendar's event (listed first).
    nonisolated static func isInvitation(_ name: String) -> Bool {
        let prefix = String(localized: "Uitnodiging: \("")", bundle: .module)
        return !prefix.isEmpty && name.hasPrefix(prefix)
    }

    private func intake(
        _ name: String, to target: WordTarget, first: Bool = false,
        read: @escaping @Sendable (SpokenLanguage) async throws -> String
    ) {
        // The same document again: the newer one counts (the words already found stay).
        for entry in documents where entry.name == name && entry.targets == [target] { forget(entry.id) }
        let entry = DocumentEntry(
            id: UUID(), name: name, targets: [target], state: .reading, searchingMore: false, found: [], excluded: [])
        if first { documents.insert(entry, at: 0) } else { documents.append(entry) }
        let id = entry.id
        let language = language(of: target)
        let pieces = tokenPieces
        let model = models.languageModel
        // The text lives in this task only (invariant 9).
        documentTasks[id] = Task { [weak self] in
            let text: String
            do {
                text = try await read(language)
            } catch is CancellationError {
                return
            } catch {
                self?.documentFailed(id)
                self?.documentTasks[id] = nil
                return
            }
            let rules = await Self.glossaryRules(text, pieces: pieces, language: language)
            guard let self, !Task.isCancelled, documentFound(id, rules) else { return }
            if model.isAvailable(for: language) {
                setSearchingMore(id, true)
                if let all = try? await Self.glossaryFind(text, pieces: pieces, language: language, model: model),
                   !Task.isCancelled {
                    _ = documentFound(id, all)
                }
                setSearchingMore(id, false)
            }
            documentTasks[id] = nil
        }
    }

    @concurrent
    nonisolated private static func glossaryRules(
        _ text: String, pieces: [String], language: SpokenLanguage
    ) async -> [FoundTerm] {
        Glossary.rules(text, pieces: pieces, language: language)
    }

    @concurrent
    nonisolated private static func glossaryFind(
        _ text: String, pieces: [String], language: SpokenLanguage, model: any LanguageModel
    ) async throws -> [FoundTerm] {
        try await Glossary.find(text, pieces: pieces, language: language, model: model).terms
    }

    /// The language a target's words are found in.
    private func language(of target: WordTarget) -> SpokenLanguage {
        switch target {
        case .context(let id): context(id)?.language ?? .nl
        case .recording(let id): recording(id)?.spokenLanguage ?? .nl
        case .draft(let id): draft(id).flatMap { context($0.context)?.language } ?? .nl
        }
    }

    /// Words found in a document: on each of its targets as they are now (D43), the new ones best
    /// first up to the allowance (D24), in one change per target (D42). Words already there stay.
    /// Only words this document had not found before are added: the model's answer repeats the
    /// rules' words, and one the person took off the list meanwhile stays off. False when the
    /// document is gone.
    private func documentFound(_ id: UUID, _ found: [FoundTerm]) -> Bool {
        guard let i = documents.firstIndex(where: { $0.id == id }) else { return false }
        let name = documents[i].name
        let known = Set(documents[i].found.map(\.text))
        let words = Glossary.words(found, source: name).filter { !known.contains($0.text) }
        documents[i].state = .found
        documents[i].found += words
        let excluded = documents[i].excluded
        for target in documents[i].targets {
            let list = self.words(of: target)
            let have = Set(list.map(\.text)).union(contextTexts(of: target))
            // A context's list is made by people: the limit is per document there.
            let used = switch target {
            case .context: list.count { $0.source == name }
            case .recording, .draft: list.count { $0.source != nil }
            }
            let new = words.filter { !have.contains($0.text) && !excluded.contains($0.text) }
                .prefix(max(0, Self.maxDocumentWords - used))
            guard !new.isEmpty else { continue }
            addWords(Array(new), to: target)
            if case .recording(let r) = target, active?.id == r {
                showDocumentNote(.init(count: new.count, name: name, failed: false))
            }
        }
        return true
    }

    private func setSearchingMore(_ id: UUID, _ on: Bool) {
        guard let i = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[i].searchingMore = on
    }

    /// "Kon … niet lezen": on the recording screen while recording, else as a message (the sheet
    /// shows it in its row).
    private func documentFailed(_ id: UUID) {
        guard let i = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[i].state = .failed
        documents[i].searchingMore = false
        let name = documents[i].name
        if let active, documents[i].targets.contains(.recording(active.id)) {
            showDocumentNote(.init(count: 0, name: name, failed: true))
        } else if prepare == nil {
            documentError = String(localized: "Kon \(name) niet lezen", bundle: .module)
        }
    }

    private func showDocumentNote(_ note: ActiveRecording.DocumentNote) {
        active?.documentNote = note
        Task { [weak self] in
            guard let time = self?.documentNoteShownFor else { return }
            try? await Task.sleep(for: time)
            if self?.active?.documentNote?.id == note.id { self?.active?.documentNote = nil }
        }
    }

    /// A word's checkbox under its document ("Bekijken"): off takes it off the lists, on puts it
    /// back.
    public func setWord(_ text: String, included: Bool, in document: UUID) {
        guard let i = documents.firstIndex(where: { $0.id == document }) else { return }
        let name = documents[i].name
        if included {
            documents[i].excluded.remove(text)
            guard let term = documents[i].found.first(where: { $0.text == text }) else { return }
            for target in documents[i].targets
            where !words(of: target).contains(where: { $0.text == text }) && !contextTexts(of: target).contains(text) {
                addWords([term], to: target)
            }
        } else {
            documents[i].excluded.insert(text)
            for target in documents[i].targets {
                let ids = Set(words(of: target).filter { $0.text == text && $0.source == name }.map(\.id))
                if !ids.isEmpty { removeWords(ids, from: target) }
            }
        }
    }

    /// Whether a found word is on the document's (first) list, or for a recording on its
    /// context's list already.
    public func isIncluded(_ text: String, in document: DocumentEntry) -> Bool {
        guard let target = document.targets.first else { return false }
        return words(of: target).contains { $0.text == text } || contextTexts(of: target).contains(text)
    }

    /// The context whose list has this found word, for a recording's or a draft's document: the
    /// word is used from there, so its checkbox can't take it off.
    public func contextListing(_ text: String, in document: DocumentEntry) -> RecordingContext? {
        guard let target = document.targets.first, let context = context(for: target),
              context.terms.contains(where: { $0.text == text })
        else { return nil }
        return context
    }

    /// The context a recording's or a draft's words go with; nil for a context's own list.
    private func context(for target: WordTarget) -> RecordingContext? {
        switch target {
        case .context: nil
        case .recording(let r): recording(r).map { context(of: $0) }
        case .draft(let d): draft(d).flatMap { context($0.context) }
        }
    }

    /// The words of the context a recording's or a draft's words go with. A document's word that
    /// is on it already is not put on the recording's own list too: both lists are used.
    private func contextTexts(of target: WordTarget) -> Set<String> {
        Set(context(for: target)?.terms.map(\.text) ?? [])
    }

    /// Takes a document's words off the list, in one step (ADR 0010 section 3). Words a person
    /// typed stay.
    public func removeDocument(named name: String, from target: WordTarget, undo: UndoManager? = nil) {
        for entry in documents where entry.name == name && entry.targets.contains(target) {
            removeTarget(target, from: entry.id)
        }
        let ids = Set(words(of: target).filter { $0.source == name }.map(\.id))
        guard !ids.isEmpty else { return }
        removeWords(ids, from: target, undo: undo, action: String(localized: "Stuk verwijderen", bundle: .module))
    }

    /// The documents a target's words come from, the calendar's event first: those of this
    /// session with the words found in them, and the `source`s of its words (D30).
    public func documentNames(of target: WordTarget) -> [(name: String, count: Int)] {
        var names: [String] = []
        var counts: [String: Int] = [:]
        for entry in documents where entry.targets.contains(target) && !names.contains(entry.name) {
            names.append(entry.name)
        }
        for term in words(of: target) {
            guard let source = term.source else { continue }
            if !names.contains(source) { names.append(source) }
            counts[source, default: 0] += 1
        }
        let ordered = names.filter(Self.isInvitation) + names.filter { !Self.isInvitation($0) }
        return ordered.map { name in
            (name, document(named: name, for: target).map(\.found.count) ?? counts[name] ?? 0)
        }
    }

    /// The document of this session with this name, for this target (the newest).
    public func document(named name: String, for target: WordTarget) -> DocumentEntry? {
        documents.last { $0.name == name && $0.targets.contains(target) }
    }

    /// A recording or context was deleted: documents stop reading for it, its file panel request
    /// goes, and its "Woorden en stukken" closes.
    func targetDeleted(_ target: WordTarget) {
        for entry in documents where entry.targets.contains(target) { removeTarget(target, from: entry.id) }
        if addDocumentsRequest == target { addDocumentsRequest = nil }
        if case .recording(let id) = target, case .words(id) = prepare { prepare = nil }
    }

    private func removeTarget(_ target: WordTarget, from id: UUID) {
        guard let i = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[i].targets.removeAll { $0 == target }
        if documents[i].targets.isEmpty { forget(id) }
    }

    /// Stops reading the document and forgets it.
    private func forget(_ id: UUID) {
        documentTasks.removeValue(forKey: id)?.cancel()
        documents.removeAll { $0.id == id }
    }
}
