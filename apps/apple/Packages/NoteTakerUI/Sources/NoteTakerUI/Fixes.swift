import Foundation
import SttKit

/// Fixing words in a transcript (ADR 0006): select words, type what it should say. The same
/// mistake elsewhere in the recording is found and can be fixed too, and the word can be
/// remembered in a word list for next recordings. Fixed words are never changed automatically.
extension AppModel {
    /// Where a fixed word is remembered.
    public enum Remember: Hashable, Sendable {
        case nowhere
        case list(UUID)
        case newList
    }

    private static let rememberKey = "FixWordList"

    /// The choice of the last fix, for the next one: a list that still exists, or "not
    /// remembered". Before the first fix, the first list in use.
    public var lastRemember: Remember {
        get {
            switch UserDefaults.standard.string(forKey: Self.rememberKey) {
            case "none": return .nowhere
            case let id?: if let id = UUID(uuidString: id), wordList(id) != nil { return .list(id) }
            case nil: break
            }
            return (wordLists.first(where: \.inUse) ?? wordLists.first).map { .list($0.id) } ?? .nowhere
        }
        set {
            switch newValue {
            case .nowhere: UserDefaults.standard.set("none", forKey: Self.rememberKey)
            case .list(let id): UserDefaults.standard.set(id.uuidString, forKey: Self.rememberKey)
            case .newList: break
            }
        }
    }

    /// The other places in a recording that `edit` may apply to.
    public func searchFix(_ id: UUID, edit: Edit) async throws -> CorrectionSearch {
        guard let transcript = await transcript(for: id) else { throw CancellationError() }
        let engines = try await readyEngines()
        let audio = try MappedAudioFile(url: store.analysisURL(for: id))
        return try await Corrections.search(transcript, edit: edit, audio: audio, asr: engines.asr)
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
            var list: UUID?
            switch remember {
            case .nowhere: break
            case .list(let id): list = id
            case .newList: list = newWordList(select: false, undo: undo)
            }
            if let list {
                // A difference in case only ("leiden" → "Leiden") is not an alternative: that
                // would write the name over every ordinary word.
                let sameLetters = Self.letters(edit.wrong).lowercased() == Self.letters(edit.right).lowercased()
                addWord(edit.right, alternatives: sameLetters ? [] : [edit.wrong], to: list, undo: undo)
            }
            // A new list is the choice for the next fix.
            lastRemember = list.map { .list($0) } ?? .nowhere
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
