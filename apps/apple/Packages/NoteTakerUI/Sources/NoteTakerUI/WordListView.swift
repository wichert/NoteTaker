import SttKit
import SwiftUI

/// One word list: its name, whether new recordings use it, and its words with the other ways
/// they are said ("ook gezegd als").
struct WordListView: View {
    @Bindable var model: AppModel
    let list: WordList
    @Environment(\.undoManager) private var undo
    @State private var selection: Set<UUID> = []
    @State private var newWord = ""
    @State private var newAlternatives = ""
    @FocusState private var focus: Field?

    private enum Field: Hashable { case word, alternatives }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                CommitField(
                    value: list.title, prompt: Text("Naam van de lijst", bundle: .module), font: .title2.weight(.semibold)
                ) { model.renameWordList(list.id, to: $0, undo: undo) }
                Toggle(
                    isOn: Binding(get: { list.inUse }, set: { model.setWordList(list.id, inUse: $0, undo: undo) })
                ) { Text("Gebruiken bij nieuwe opnames", bundle: .module) }
                    .toggleStyle(.switch)
                // No fixedSize here: a text that sizes its own height makes the split view's layout
                // loop, and the sidebar goes blank.
                Text(
                    "Notulist schrijft deze woorden zoals ze hier staan, als ze in een nieuwe opname of import worden gezegd. Bij „ook gezegd als” zet je hoe het verkeerd op papier kwam, of hoe het klinkt.",
                    bundle: .module
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                addRow
            }
            .padding(16)
            Divider()
            // The table scrolls and may shrink; the empty message lies over it, so it never makes
            // the window's content taller than the window.
            table.frame(minHeight: 120, maxHeight: .infinity).overlay {
                if list.terms.isEmpty {
                    ContentUnavailableView {
                        Label { Text("Nog geen woorden", bundle: .module) } icon: {
                            Image(systemName: "character.book.closed")
                        }
                    } description: {
                        Text("Voeg namen en vaktermen toe die vaak verkeerd worden geschreven.", bundle: .module)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(list.title)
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
        Table(list.terms, selection: $selection) {
            TableColumn(Text("Woord", bundle: .module)) { term in
                CommitField(value: term.text, prompt: Text("Woord", bundle: .module)) { text in
                    model.updateWord(term.id, in: list.id, text: text, alternatives: term.alternatives, undo: undo)
                }
            }
            TableColumn(Text("Ook gezegd als", bundle: .module)) { term in
                CommitField(
                    value: term.alternatives.joined(separator: ", "), prompt: Text("—", bundle: .module)
                ) { text in
                    model.updateWord(
                        term.id, in: list.id, text: term.text, alternatives: AppModel.alternatives(from: text), undo: undo)
                }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            Button(role: .destructive) { remove(ids) } label: { Text("Verwijderen", bundle: .module) }
                .disabled(ids.isEmpty)
        }
        .onDeleteCommand { remove(selection) }
    }

    private func add() {
        guard model.addWord(newWord, alternatives: AppModel.alternatives(from: newAlternatives), to: list.id, undo: undo)
            != nil
        else { return }
        newWord = ""
        newAlternatives = ""
        focus = .word
    }

    private func remove(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        model.removeWords(ids, from: list.id, undo: undo)
        selection.subtract(ids)
    }
}

/// Text that is edited in place and handed to `commit` on Return or when the field loses focus.
private struct CommitField: View {
    let value: String
    let prompt: Text
    var font: Font = .body
    let commit: (String) -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        TextField(text: $draft, prompt: prompt) { prompt }
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(font)
            .focused($focused)
            .onAppear { draft = value }
            .onChange(of: value) { _, new in if !focused { draft = new } }
            .onChange(of: focused) { _, now in if !now { save() } }
            .onSubmit(save)
    }

    private func save() {
        if draft != value { commit(draft) }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft = value }
    }
}
