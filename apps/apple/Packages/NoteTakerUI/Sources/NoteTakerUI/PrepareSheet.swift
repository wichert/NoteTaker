import SttKit
import SwiftUI

/// One sheet everywhere (mockup 7): before a recording "Opname voorbereiden" (or "Vergadering
/// voorbereiden", "Import voorbereiden"), during and after it "Woorden en stukken". The context,
/// the recording's own words, and the documents they come from.
struct PrepareSheet: View {
    @Bindable var model: AppModel
    let request: AppModel.PrepareRequest
    @Environment(\.undoManager) private var undo
    /// Documents whose words are shown, each with a checkbox.
    @State private var open: Set<String> = []
    @State private var showsContextWords = false
    @State private var dropTargeted = false

    private var target: AppModel.WordTarget { request.target }

    /// The draft as it is now: its words grow while documents are read.
    private var draft: AppModel.PrepareDraft? {
        guard case .draft(let draft) = request else { return nil }
        return model.draft(draft.id) ?? draft
    }

    private var recording: Recording? {
        guard case .words(let id) = request else { return nil }
        return model.recording(id)
    }

    private var context: RecordingContext? {
        if let draft { return model.context(draft.context) }
        return recording.map(model.context(of:))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            title.font(.title3.weight(.semibold))
            contextRow
            header(Text("Woorden van deze opname", bundle: .module))
            WordTable(model: model, target: target, showsOrigin: true, inset: 0)
                .frame(height: 200)
            header(Text("Stukken", bundle: .module))
            documents
            dropZone
            notes
            buttons
                .padding(.top, 4)
            if recording != nil {
                Text(wordsNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(20)
        .frame(width: 580)
        .dropDestination(for: URL.self) { urls, _ in
            // Links are not taken: a document is read on this Mac.
            let files = urls.filter(\.isFileURL)
            model.addDocuments(files, to: target)
            return !files.isEmpty
        } isTargeted: { dropTargeted = $0 }
        // The sheet covers the library, whose file panel can't be shown meanwhile.
        .modifier(DocumentImporter(model: model))
    }

    @ViewBuilder private var title: some View {
        switch draft?.kind {
        case .record: Text("Opname voorbereiden", bundle: .module)
        case .meeting: Text("Vergadering voorbereiden", bundle: .module)
        case .importing: Text("Import voorbereiden", bundle: .module)
        case nil: Text("Woorden en stukken", bundle: .module)
        }
    }

    private func header(_ text: Text) -> some View {
        text.font(.headline).padding(.top, 4)
    }

    /// The context, a pop-up: for a recording that exists, choosing another moves it.
    private var contextRow: some View {
        HStack(spacing: 8) {
            Text("Context", bundle: .module)
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .leading)
            if let context {
                Picker(selection: Binding(get: { context.id }, set: setContext)) {
                    ForEach(model.sidebarContexts) { c in Text(verbatim: c.name).tag(c.id) }
                } label: {
                    Text("Context", bundle: .module)
                }
                .labelsHidden()
                .fixedSize()
                // A recording keeps the language it was made in; a new one gets its context's.
                switch recording?.spokenLanguage ?? context.language {
                case .nl: Text("Nederlands", bundle: .module).foregroundStyle(.secondary)
                case .en: Text("Engels", bundle: .module).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func setContext(_ id: UUID) {
        if draft != nil {
            model.setDraftContext(id)
        } else if let recording {
            model.moveRecording(recording.id, to: id, undo: undo)
        }
    }

    // MARK: Documents

    private var documents: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.documentNames(of: target), id: \.name) { item in
                documentRow(item.name, count: item.count)
            }
        }
    }

    private func documentRow(_ name: String, count: Int) -> some View {
        let entry = model.document(named: name, for: target)
        let isOpen = open.contains(name) && !(entry?.found.isEmpty ?? true)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: Self.icon(for: name))
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(verbatim: name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                status(entry, name: name, count: count)
                Spacer(minLength: 8)
                if let entry, !entry.found.isEmpty {
                    Button {
                        if isOpen { open.remove(name) } else { open.insert(name) }
                    } label: {
                        if isOpen { Text("Verbergen", bundle: .module) } else { Text("Bekijken", bundle: .module) }
                    }
                    .buttonStyle(.link)
                }
                Button { model.removeDocument(named: name, from: target, undo: undo) } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(Text("Stuk verwijderen", bundle: .module))
                .accessibilityLabel(Text("Stuk verwijderen", bundle: .module))
            }
            if isOpen, let entry {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .leading)], alignment: .leading) {
                        ForEach(entry.found) { term in
                            let listing = model.contextListing(term.text, in: entry)
                            Toggle(isOn: Binding(
                                get: { model.isIncluded(term.text, in: entry) },
                                set: { model.setWord(term.text, included: $0, in: entry.id) }
                            )) {
                                Text(verbatim: term.text).lineLimit(1)
                            }
                            .toggleStyle(.checkbox)
                            // On the context's list already: used from there, not taken off here.
                            .disabled(listing != nil)
                            .help(listing.map {
                                Text("staat in de woordenlijst van \($0.name)", bundle: .module)
                            } ?? Text(verbatim: ""))
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    /// "34 woorden gevonden", and while the model looks: "· nog meer woorden zoeken…".
    @ViewBuilder private func status(_ entry: AppModel.DocumentEntry?, name: String, count: Int) -> some View {
        switch entry?.state {
        case .failed:
            Text("Kon \(name) niet lezen", bundle: .module).font(.callout).foregroundStyle(.orange)
        case .reading:
            ProgressView().controlSize(.small)
        case .found, nil:
            let found = String(localized: "\(count) woorden gevonden", bundle: .module)
            let more = entry?.searchingMore == true ? String(localized: "nog meer woorden zoeken…", bundle: .module) : nil
            Text(verbatim: [found, more].compactMap(\.self).joined(separator: " · "))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    static func icon(for name: String) -> String {
        if AppModel.isInvitation(name) { return "calendar" }
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "pptx", "key": return "rectangle.on.rectangle"
        case "png", "jpg", "jpeg", "heic", "tif", "tiff", "gif": return "photo"
        case "eml": return "envelope"
        default: return "doc.text"
        }
    }

    private var dropZone: some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.badge.plus")
            Text("Sleep stukken hierheen, of", bundle: .module)
            Button { model.addDocumentsRequest = target } label: { Text("Stukken toevoegen…", bundle: .module) }
                .buttonStyle(.link)
                .foregroundStyle(.tint)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(dropTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        }
    }

    // MARK: Notes and buttons

    @ViewBuilder private var notes: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let context, !context.terms.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "book")
                    Text("Ook gebruikt: \(context.terms.count) woorden van de woordenlijst van \(context.name).", bundle: .module)
                    Button { showsContextWords.toggle() } label: {
                        if showsContextWords { Text("Verbergen", bundle: .module) } else { Text("Bekijken", bundle: .module) }
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.tint)
                }
                if showsContextWords {
                    ScrollView {
                        Text(verbatim: context.terms.map(\.text).joined(separator: ", "))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 80)
                }
            }
            Label { Text("Alleen de woorden worden bewaard. De stukken blijven waar ze staan.", bundle: .module) } icon: {
                Image(systemName: "lock")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            if let draft {
                Button(role: .cancel) { model.cancelPrepared() } label: { Text("Annuleren", bundle: .module) }
                    .keyboardShortcut(.cancelAction)
                Button { Task { await model.startPrepared() } } label: {
                    switch draft.kind {
                    case .record:
                        Label { Text("Opnemen", bundle: .module) } icon: { Image(systemName: "record.circle") }
                    case .meeting:
                        Label { Text("Vergadering opnemen", bundle: .module) } icon: { Image(systemName: "person.2.wave.2") }
                    case .importing:
                        Label { Text("Importeren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.down") }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isImport(draft) && !model.canRecord)
            } else {
                Button { model.prepare = nil } label: { Text("Klaar", bundle: .module) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func isImport(_ draft: AppModel.PrepareDraft) -> Bool {
        if case .importing = draft.kind { return true }
        return false
    }

    /// What new words do now (D33).
    private var wordsNote: String {
        let going = recording.map { $0.state == .recording || $0.state == .importing } ?? false
        return going
            ? String(localized: "Nieuwe woorden worden vanaf nu gebruikt. Wat al gezegd is, wordt na afloop nagekeken.", bundle: .module)
            : String(localized: "Nieuwe woorden worden in het verslag gezocht. Wat gevonden wordt, zie je bij de suggesties.", bundle: .module)
    }
}

/// The file panel for documents ("Stukken toevoegen…"), shown while ``AppModel/addDocumentsRequest``
/// is set. The library has one; the sheet has its own, since the library can't show one under it.
struct DocumentImporter: ViewModifier {
    @Bindable var model: AppModel
    var active = true
    /// The request as it was when the panel closed (it may be cleared before the files come).
    @State private var target: AppModel.WordTarget?

    func body(content: Content) -> some View {
        content.fileImporter(
            isPresented: Binding(
                get: { active && model.addDocumentsRequest != nil },
                set: { shown in
                    guard !shown else { return }
                    if let request = model.addDocumentsRequest { target = request }
                    model.addDocumentsRequest = nil
                }),
            allowedContentTypes: DocumentText.contentTypes, allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, let target = model.addDocumentsRequest ?? target else { return }
            model.addDocuments(urls, to: target)
        }
    }
}
