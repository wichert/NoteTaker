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
    /// The word just added: scrolled to, wherever the order puts it.
    @State private var newest: UUID?
    @FocusState private var focus: Field?
    #if os(iOS)
    /// "Woorden uit … verwijderen" asks first on iOS, where undo by shaking is hard to find (as
    /// ``WordEditor`` does); the Mac has Edit > Undo.
    @State private var confirmDocument: String?
    #endif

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
            ScrollViewReader { proxy in
                table.onChange(of: newest) { _, id in
                    guard let id else { return }
                    newest = nil
                    // Once the table has its row. Not selected as well: a selected row that is
                    // scrolled away stays marked when the selection changes.
                    DispatchQueue.main.async { proxy.scrollTo(id) }
                }
            }
            .frame(minHeight: 120, maxHeight: .infinity).overlay {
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
        Table(of: WordListTerm.self, selection: $selection) {
            TableColumn(Text("Woord", bundle: .module)) { term in
                CommitField(value: term.text, prompt: Text("Woord", bundle: .module)) { text in
                    model.updateWord(term.id, in: target, text: text, alternatives: term.alternatives, undo: undo)
                }
            }
            TableColumn(Text("Ook gezegd als", bundle: .module)) { term in
                // A word from a document says where it came from until it gets an alternative; under
                // the document's title it needn't.
                CommitField(
                    value: term.alternatives.joined(separator: ", "),
                    prompt: origin(of: term) ?? Text("—", bundle: .module)
                ) { text in
                    model.updateWord(
                        term.id, in: target, text: term.text, alternatives: AppModel.alternatives(from: text), undo: undo)
                }
            }
        } rows: {
            #if os(iOS)
            // iOS puts the column titles in place of the first section's title: this empty
            // section gives up its own.
            if model.wordOrder == .document {
                Section { ForEach([WordListTerm]()) { TableRow($0) } }
            }
            #endif
            ForEach(model.wordOrder.groups(of: terms)) { group in
                if group.origin == nil {
                    ForEach(group.terms) { TableRow($0) }
                } else {
                    Section {
                        ForEach(group.terms) { TableRow($0) }
                    } header: {
                        group.title
                    }
                }
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            // A context's words from a document can be taken off together (ADR 0010 section 3).
            if case .context = target {
                ForEach(sources(of: ids), id: \.self) { source in
                    Button {
                        #if os(iOS)
                        confirmDocument = source
                        #else
                        model.removeDocument(named: source, from: target, undo: undo)
                        #endif
                    } label: {
                        Text("Woorden uit \(source) verwijderen", bundle: .module)
                    }
                }
            }
            Button(role: .destructive) { remove(ids) } label: { Text("Verwijderen", bundle: .module) }
                .disabled(ids.isEmpty)
        }
        .onDeleteKey { remove(selection) }
        #if os(iOS)
        .confirmationDialog(
            Text("Woorden uit \(confirmDocument ?? "") verwijderen?", bundle: .module),
            isPresented: Binding(get: { confirmDocument != nil }, set: { if !$0 { confirmDocument = nil } }),
            titleVisibility: .questionTitle, presenting: confirmDocument
        ) { source in
            Button(role: .destructive) { model.removeDocument(named: source, from: target, undo: undo) } label: {
                Text("\(terms.count { $0.source == source }) woorden verwijderen", bundle: .module)
            }
        } message: { _ in
            if case .context(let id) = target, let context = model.context(id) {
                Text("Ze gaan uit de woordenlijst van \(context.name). Het stuk zelf blijft waar het staat.", bundle: .module)
            }
        }
        #endif
    }

    /// "uit agenda.pdf" or "zelf toegevoegd"; nil when nothing is said, or a title says it.
    private func origin(of term: WordListTerm) -> Text? {
        switch WordDetail.of(term, showsOrigin: showsOrigin, grouped: model.wordOrder == .document) {
        case .source(let source): Text("uit \(source)", bundle: .module).foregroundStyle(.secondary)
        case .own: Text("zelf toegevoegd", bundle: .module).foregroundStyle(.secondary)
        case .alternatives, .none: nil
        }
    }

    private func add() {
        guard let id = model.addWord(
            newWord, alternatives: AppModel.alternatives(from: newAlternatives), to: target, undo: undo)
        else { return }
        newest = id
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

/// What a word's row says under the word in the iPhone's list (mockups-ios 6a): the other ways it
/// is said, else the document it comes from, else, in the sheet, that the person typed it. In a
/// list by document (`grouped`) the titles say where the words come from.
enum WordDetail: Equatable, Sendable {
    case alternatives([String])
    case source(String)
    /// "zelf toegevoegd": only where the origin is shown (the sheet, mockup 7).
    case own
    case none

    static func of(_ term: WordListTerm, showsOrigin: Bool, grouped: Bool = false) -> WordDetail {
        if !term.alternatives.isEmpty { return .alternatives(term.alternatives) }
        if grouped { return .none }
        if let source = term.source { return .source(source) }
        return showsOrigin ? .own : .none
    }
}

/// A word as changed on its own screen (mockups-ios 6b), to save once when the person is done.
struct WordEdit: Equatable, Sendable {
    var text: String
    var alternatives: [String]

    /// What the fields make of `term`: nil when that changes nothing. An emptied word keeps its
    /// text: removing it is a button of its own there.
    static func change(of term: WordListTerm, text: String, alternatives: String) -> WordEdit? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.isEmpty ? term.text : typed
        let edit = WordEdit(text: text, alternatives: AppModel.alternatives(from: alternatives).filter { $0 != text })
        return edit == WordEdit(text: term.text, alternatives: term.alternatives) ? nil : edit
    }
}
