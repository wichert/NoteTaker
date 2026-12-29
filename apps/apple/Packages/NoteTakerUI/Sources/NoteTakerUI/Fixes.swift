import Foundation
import SttKit

/// Fixing words in a transcript (ADR 0006): select words, type what it should say. The same
/// mistake elsewhere in the recording is found and can be fixed too, and the word can be
/// remembered in the recording's own word list or its context's (mockup 14). Fixed words are never
/// changed automatically.
extension AppModel {
    /// Where a fixed word is remembered.
    public enum Remember: Hashable, Sendable {
        case nowhere
        /// The recording's own words.
        case recording
        /// The word list of the recording's context.
        case context
    }

    private static let rememberKey = "FixWordList"

    /// The choice of the last fix, for the next one; the context before the first fix. (A word
    /// list's id, from before contexts, reads as the context.)
    public var lastRemember: Remember {
        get {
            switch defaults.string(forKey: Self.rememberKey) {
            case "none": .nowhere
            case "recording": .recording
            default: .context
            }
        }
        set {
            let value = switch newValue {
            case .nowhere: "none"
            case .recording: "recording"
            case .context: "context"
            }
            defaults.set(value, forKey: Self.rememberKey)
        }
    }

    /// Where "Onthouden in" starts for this recording: the last choice, but a private recording's
    /// words don't go on the list of a context that syncs by themselves (ADR 0012 section 1).
    public func firstRemember(for id: UUID) -> Remember {
        guard lastRemember == .context, let r = recording(id), isPrivateInSyncedContext(r) else { return lastRemember }
        return .recording
    }

    /// The other places in a recording that `edit` may apply to.
    public func searchFix(_ id: UUID, edit: Edit) async throws -> CorrectionSearch {
        guard let transcript = await transcript(for: id), let recording = recording(id) else { throw CancellationError() }
        let engines = try await readyEngines()
        let audio = try await analysisAudio(for: recording)
        return try await Corrections.search(
            transcript, edit: edit, audio: audio, asr: engines.asr, language: recording.spokenLanguage)
    }

    /// Writes a fix: here only, or also at the `accepted` places of `search` (which must be the
    /// search for this `edit`). One undo step, together with remembering the word.
    public func applyFix(
        _ id: UUID, edit: Edit, search: CorrectionSearch? = nil, accepted: [UInt32] = [],
        remember: Remember = .nowhere, undo: UndoManager? = nil
    ) async {
        guard let old = await transcript(for: id) else { return }
        // No waiting from here on: the changes below register as one undo step.
        let new =
            if let search, search.edit == edit {
                search.apply(accepted: accepted)
            } else {
                Corrections.edit(old, first: edit.first, count: edit.count, text: edit.text)
            }
        let action = String(localized: "Verbeteren", bundle: .module)
        if new != old { replaceTranscript(id, with: new, undo: undo, action: action) }
        if Self.worthRemembering(wrong: edit.wrong, right: edit.right) {
            // A difference in case only ("leiden" → "Leiden") is not an alternative: that would
            // write the name over every ordinary word.
            let sameLetters = Self.letters(edit.wrong).lowercased() == Self.letters(edit.right).lowercased()
            let term = WordListTerm(text: edit.right, alternatives: sameLetters ? [] : [edit.wrong])
            let target: WordTarget? =
                switch remember {
                case .nowhere: nil
                case .recording: .recording(id)
                // One whose context isn't here can only remember it itself (ADR 0012).
                case .context: recording(id).map { r in
                    r.contextId != nil && RecordingStore.knownContext(of: r, in: contexts) == nil
                        ? .recording(id) : .context(context(of: r).id)
                }
                }
            if let target {
                // The fix's own search covered the word (D14): it is applied first, so the list's
                // change doesn't bring these places back as suggestions.
                markApplied(id, term, undo: undo, action: action)
                addWords([term], to: target, undo: undo)
            }
            // A word a person wrote counts as said (ADR 0010 section 5), remembered or not.
            updateSpoken(id, adding: [term])
            // Not when it only started at the recording because that one is private.
            if remember != firstRemember(for: id) { lastRemember = remember }
        }
        undo?.setActionName(action)
    }

    /// Adds a word to the words a recording's transcript is up to date with.
    private func markApplied(_ id: UUID, _ term: WordListTerm, undo: UndoManager?, action: String) {
        guard let r = recording(id) else { return }
        setApplied(id, WordListTerm.merged([r.applied ?? [], [term]]), undo: undo, action: action)
    }

    private func setApplied(_ id: UUID, _ applied: [WordListTerm], undo: UndoManager?, action: String) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].isDamaged != true else { return }
        let old = recordings[i].applied ?? []
        guard old != applied else { return }
        let stored = applied.isEmpty ? nil : applied
        recordings[i].applied = stored
        updateStored(id) { $0.applied = stored }
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.setApplied(id, old, undo: undo, action: action) }
        }
        undo?.setActionName(action)
    }

    /// A fix of words, not only of punctuation (``Corrections/changesWords(wrong:right:)``): it is
    /// searched for elsewhere and can be remembered.
    nonisolated public static func worthRemembering(wrong: String, right: String) -> Bool {
        Corrections.changesWords(wrong: wrong, right: right)
    }

    nonisolated static func letters(_ s: String) -> String {
        String(s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
}
