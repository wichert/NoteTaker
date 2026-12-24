#if os(iOS)
import SttKit
import SwiftUI

/// A context's word list, pushed from its page in the iPhone's stack (mockups-ios 6a): the list,
/// and "Stukken toevoegen…" to take words from a document in Files.
struct WordListScreen: View {
    let model: AppModel
    let contextId: UUID

    var body: some View {
        if model.context(contextId) != nil {
            List {
                WordList(model: model, target: .context(contextId)) { LibraryRoute.word(context: contextId, term: $0) }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Text("Woordenlijst", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    // The library's file panel shows it.
                    Button { model.addDocumentsRequest = .context(contextId) } label: {
                        Label { Text("Stukken toevoegen…", bundle: .module) } icon: { Image(systemName: "doc.badge.plus") }
                    }
                }
            }
        }
    }
}

/// A word list in a compact width (mockups-ios 6a), in place of ``WordTable``'s table: a section
/// to add a word, then the words in the order chosen, each with what ``WordDetail`` says under
/// it. A tap opens the word's screen (``WordEditor``, pushed as `route`), a swipe to the left
/// removes it. Sections for the caller's `List`: a context's list, and the words in "Opname
/// voorbereiden…".
struct WordList<Route: Hashable>: View {
    @Bindable var model: AppModel
    let target: AppModel.WordTarget
    /// Words without alternatives say "zelf toegevoegd" if no document gave them (the sheet).
    var showsOrigin = false
    /// Above the add section (the sheet's "Woorden van deze opname").
    var title: Text?
    /// What a word's row pushes, from its id.
    let route: (UUID) -> Route
    @Environment(\.undoManager) private var undo
    @State private var newWord = ""
    @State private var newAlternatives = ""
    /// "Woord of naam" is asked to take the keyboard (after a word was added).
    @State private var wordTakesFocus = false

    private var terms: [WordListTerm] { model.words(of: target) }

    var body: some View {
        Section {
            // Return in either field adds the word (mockups-ios 6a), and the keyboard stays up in
            // "Woord of naam" for the next one.
            ReturnField(
                placeholder: String(localized: "Woord of naam", bundle: .module), text: $newWord,
                takesFocus: $wordTakesFocus, onReturn: add)
            ReturnField(
                placeholder: String(localized: "Ook gezegd als (mag leeg)", bundle: .module), text: $newAlternatives,
                // The misspellings are on purpose.
                capitalization: .none, takesFocus: .constant(false), onReturn: add)
            Button { add() } label: {
                Label { Text("Toevoegen", bundle: .module) } icon: { Image(systemName: "plus") }
            }
            .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            if let title { title }
        }
        if terms.isEmpty {
            Section {
                ContentUnavailableView {
                    Label { Text("Nog geen woorden", bundle: .module) } icon: {
                        Image(systemName: "character.book.closed")
                    }
                } description: {
                    Text("Voeg namen en vaktermen toe die vaak verkeerd worden geschreven.", bundle: .module)
                }
                .listRowBackground(Color.clear)
            }
        } else {
            Section {
                WordOrderPicker(model: model)
            } header: {
                Text("\(terms.count) woorden", bundle: .module)
            }
            ForEach(model.wordOrder.groups(of: terms)) { group in
                Section {
                    ForEach(group.terms, content: row)
                } header: {
                    if group.origin != nil { group.title }
                }
            }
        }
    }

    private func row(_ term: WordListTerm) -> some View {
        NavigationLink(value: route(term.id)) {
            WordRow(
                text: term.text,
                detail: .of(term, showsOrigin: showsOrigin, grouped: model.wordOrder == .document))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            // Undone by shaking, or with three fingers.
            Button(role: .destructive) {
                model.removeWords([term.id], from: target, undo: undo)
            } label: {
                // Text, not a Label: a swipe button shows only a Label's icon.
                Text("Verwijderen", bundle: .module)
            }
        }
    }

    /// Adds the word; false if there is none (Return then puts the keyboard away).
    @discardableResult
    private func add() -> Bool {
        guard model.addWord(newWord, alternatives: AppModel.alternatives(from: newAlternatives), to: target, undo: undo)
            != nil
        else { return false }
        newWord = ""
        newAlternatives = ""
        wordTakesFocus = true
        return true
    }
}

/// A one-line field whose Return keeps the keyboard up. SwiftUI's `TextField` ends the editing
/// on Return, and what is typed while the keyboard comes back is lost.
struct ReturnField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var capitalization: UITextAutocapitalizationType = .sentences
    /// Set to take the keyboard; it is set back once it has.
    @Binding var takesFocus: Bool
    /// Return; true when it took the text (the field is then empty), false puts the keyboard away.
    let onReturn: () -> Bool

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.clearButtonMode = .whileEditing
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        field.autocapitalizationType = capitalization
        if takesFocus {
            // Straight from the other field: the keyboard never goes away in between.
            DispatchQueue.main.async {
                field.becomeFirstResponder()
                takesFocus = false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ReturnField

        init(_ parent: ReturnField) { self.parent = parent }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            if parent.onReturn() {
                // Now, not at the view's next update: what is typed right away starts afresh.
                field.text = ""
            } else {
                field.resignFirstResponder()
            }
            return false
        }
    }
}

/// A word, and under it what ``WordDetail`` says.
private struct WordRow: View {
    let text: String
    let detail: WordDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: text)
            Group {
                switch detail {
                case .alternatives(let alternatives):
                    Text("Ook gezegd als: \(alternatives.joined(separator: ", "))", bundle: .module)
                case .source(let source):
                    Text("uit \(source)", bundle: .module)
                case .own:
                    Text("zelf toegevoegd", bundle: .module)
                case .none:
                    EmptyView()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
    }
}

/// One word's screen (mockups-ios 6b): how it is written and the other ways it is said, saved
/// once on leaving or on Return (one undo step); "Verwijderen", and for a context's word from a
/// document "Woorden uit … verwijderen", which asks first.
struct WordEditor: View {
    @Bindable var model: AppModel
    let target: AppModel.WordTarget
    let termId: UUID
    @Environment(\.undoManager) private var undo
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var alternatives = ""
    @State private var loaded = false
    /// Removed here, or gone (undone, its document's words removed): the screen closes.
    @State private var leaving = false
    @State private var confirmsDocument = false
    @FocusState private var focus: Field?

    private enum Field: Hashable { case word, alternatives }

    private var term: WordListTerm? { model.words(of: target).first { $0.id == termId } }

    /// A context's word from a document: its words can go together (ADR 0010 section 3).
    private var document: String? {
        guard case .context = target else { return nil }
        return term?.source
    }

    var body: some View {
        Form {
            if let term { fields(term) }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(Text("Woord", bundle: .module))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .onDisappear(perform: save)
        .onChange(of: term) { _, term in
            guard let term else { return close() }
            // Changed elsewhere (an undo) while nobody types here.
            if focus == nil { show(term) }
        }
        .confirmationDialog(
            Text("Woorden uit \(document ?? "") verwijderen?", bundle: .module),
            isPresented: $confirmsDocument, titleVisibility: .visible, presenting: document
        ) { source in
            Button(role: .destructive) {
                model.removeDocument(named: source, from: target, undo: undo)
                close()
            } label: {
                Text("\(count(from: source)) woorden verwijderen", bundle: .module)
            }
        } message: { _ in
            if case .context(let id) = target, let context = model.context(id) {
                Text("Ze gaan uit de woordenlijst van \(context.name). Het stuk zelf blijft waar het staat.", bundle: .module)
            }
        }
    }

    @ViewBuilder private func fields(_ term: WordListTerm) -> some View {
        Section {
            // Emptied, it keeps what it was: shown as the prompt meanwhile.
            TextField(text: $text, prompt: Text(verbatim: term.text)) { Text("Woord", bundle: .module) }
                .focused($focus, equals: .word)
                .autocorrectionDisabled()
                .onSubmit(save)
        } header: {
            Text("Woord", bundle: .module)
        }
        Section {
            // No example: the text under it says what goes here.
            TextField(text: $alternatives, prompt: Text(verbatim: "")) { Text("Ook gezegd als", bundle: .module) }
                .focused($focus, equals: .alternatives)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit(save)
        } header: {
            Text("Ook gezegd als", bundle: .module)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    "Hoe het woord verkeerd wordt geschreven, of anders wordt uitgesproken. Meer dan één: met een komma ertussen.",
                    bundle: .module)
                if let source = term.source {
                    Text("Uit \(source).", bundle: .module)
                }
            }
        }
        Section {
            Button(role: .destructive) {
                model.removeWords([termId], from: target, undo: undo)
                close()
            } label: {
                Text("Verwijderen", bundle: .module)
            }
            if let document {
                Button(role: .destructive) { confirmsDocument = true } label: {
                    LabeledContent {
                        Text(verbatim: "\(count(from: document))")
                    } label: {
                        Text("Woorden uit \(document) verwijderen", bundle: .module)
                    }
                }
            }
        }
    }

    /// How many words on the list came from the document.
    private func count(from source: String) -> Int {
        model.words(of: target).count { $0.source == source }
    }

    private func load() {
        guard !loaded, let term else { return }
        loaded = true
        show(term)
    }

    private func show(_ term: WordListTerm) {
        text = term.text
        alternatives = term.alternatives.joined(separator: ", ")
    }

    private func save() {
        guard !leaving, let term else { return }
        if let edit = WordEdit.change(of: term, text: text, alternatives: alternatives) {
            model.updateWord(termId, in: target, text: edit.text, alternatives: edit.alternatives, undo: undo)
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = term.text }
    }

    /// Once, however it is asked for.
    private func close() {
        guard !leaving else { return }
        leaving = true
        dismiss()
    }
}
#endif
