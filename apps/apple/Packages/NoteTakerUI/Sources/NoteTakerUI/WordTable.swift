import SttKit
import SwiftUI

/// A word list to edit: a row to add a word with the other ways it is said ("ook gezegd als"),
/// and the words in a table. Used for a context's list and a recording's own.
struct WordTable: View {
    @Bindable var model: AppModel
    let target: AppModel.WordTarget
    /// Words without alternatives say where they come from: "uit agenda.pdf" or "zelf
    /// toegevoegd" (the sheet, mockup 7).
    var showsOrigin = false
    /// Space left and right of the add row.
    var inset: CGFloat = 16
    @Environment(\.undoManager) private var undo
    @State private var selection: Set<UUID> = []
    @State private var newWord = ""
    @State private var newAlternatives = ""
    @FocusState private var focus: Field?

    private enum Field: Hashable { case word, alternatives }

    private var terms: [WordListTerm] { model.words(of: target) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            addRow
                .padding(.horizontal, inset)
                .padding(.bottom, 12)
            Divider()
            // The table scrolls and may shrink; the empty message lies over it, so it never makes
            // the window's content taller than the window.
            table.frame(minHeight: 120, maxHeight: .infinity).overlay {
                if terms.isEmpty {
                    ContentUnavailableView {
                        Label { Text("Nog geen woorden", bundle: .module) } icon: {
                            Image(systemName: "character.book.closed")
                        }
                    } description: {
                        Text("Voeg namen en vaktermen toe die vaak verkeerd worden geschreven.", bundle: .module)
                    }
                    // Below the column titles: in a low table (the sheet) it would cover them.
                    .padding(.top, 28)
                }
            }
        }
    }

    private var addRow: some View {
        HStack(spacing: 8) {
            TextField(text: $newWord, prompt: Text("Woord of naam", bundle: .module)) {
                Text("Woord", bundle: .module)
            }
            .focused($focus, equals: .word)
            .onSubmit(add)
            TextField(text: $newAlternatives, prompt: Text("Ook gezegd als (mag leeg)", bundle: .module)) {
                Text("Ook gezegd als", bundle: .module)
            }
            .focused($focus, equals: .alternatives)
            .onSubmit(add)
            Button(action: add) { Text("Toevoegen", bundle: .module) }
                .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .textFieldStyle(.roundedBorder)
    }

    private var table: some View {
        Table(terms, selection: $selection) {
            TableColumn(Text("Woord", bundle: .module)) { term in
                CommitField(value: term.text, prompt: Text("Woord", bundle: .module)) { text in
                    model.updateWord(term.id, in: target, text: text, alternatives: term.alternatives, undo: undo)
                }
            }
            TableColumn(Text("Ook gezegd als", bundle: .module)) { term in
                // A word from a document says where it came from until it gets an alternative.
                CommitField(
                    value: term.alternatives.joined(separator: ", "),
                    prompt: term.source.map { Text("uit \($0)", bundle: .module).foregroundStyle(.secondary) }
                        ?? (showsOrigin
                            ? Text("zelf toegevoegd", bundle: .module).foregroundStyle(.secondary)
                            : Text("—", bundle: .module))
                ) { text in
                    model.updateWord(
                        term.id, in: target, text: term.text, alternatives: AppModel.alternatives(from: text), undo: undo)
                }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            // A context's words from a document can be taken off together (ADR 0010 section 3).
            if case .context = target {
                ForEach(sources(of: ids), id: \.self) { source in
                    Button { model.removeDocument(named: source, from: target, undo: undo) } label: {
                        Text("Woorden uit \(source) verwijderen", bundle: .module)
                    }
                }
            }
            Button(role: .destructive) { remove(ids) } label: { Text("Verwijderen", bundle: .module) }
                .disabled(ids.isEmpty)
        }
        .onDeleteCommand { remove(selection) }
    }

    private func add() {
        guard model.addWord(newWord, alternatives: AppModel.alternatives(from: newAlternatives), to: target, undo: undo)
            != nil
        else { return }
        newWord = ""
        newAlternatives = ""
        focus = .word
    }

    /// The documents the words come from, each once, in list order.
    private func sources(of ids: Set<UUID>) -> [String] {
        var out: [String] = []
        for term in terms where ids.contains(term.id) {
            if let source = term.source, !out.contains(source) { out.append(source) }
        }
        return out
    }

    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        model.removeWords(ids, from: target, undo: undo)
        selection.subtract(ids)
    }
}
