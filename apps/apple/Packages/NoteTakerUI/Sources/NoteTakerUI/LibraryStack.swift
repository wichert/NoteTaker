#if os(iOS)
import SttKit
import SwiftUI

/// What the rows and pages of the iOS library ask ``LibraryView`` to do: its questions and fields
/// are there, shared by the stack and the split view.
struct LibraryActions {
    /// "Naam wijzigen…" on a recording.
    var rename: (Recording) -> Void
    /// "Verwijderen…" on a recording: asks first.
    var delete: (Recording) -> Void
    /// "Naam wijzigen…" on a context.
    var renameContext: (RecordingContext) -> Void
    /// "Nieuwe context": on the iPhone it asks for the name first.
    var newContext: () -> Void
    var showSettings: () -> Void
}

/// The iPhone's library (mockups-ios 1a–1d): the contexts, a context's page with its recordings,
/// a recording; the search over all of it at the root. The path follows the model's selection
/// both ways (``LibraryRoute``), so a new recording, an interrupted one at launch or the Live
/// Activity's link opens on its context's page.
struct LibraryStack: View {
    @Bindable var model: AppModel
    @Binding var search: String
    let actions: LibraryActions
    @State private var path: [LibraryRoute]

    init(model: AppModel, search: Binding<String>, actions: LibraryActions) {
        self.model = model
        _search = search
        self.actions = actions
        _path = State(initialValue: LibraryRoute.path(for: model.selection, from: [], in: .init(model)))
    }

    /// What the path follows: the selection, and the context of a selected recording (moved to
    /// another one, its page goes along).
    private var shown: [UUID?] {
        [model.selection, model.selection.flatMap(model.recording).map { model.context(of: $0).id }]
    }

    var body: some View {
        NavigationStack(path: $path) {
            LibraryRoot(model: model, search: LibrarySearch(model: model, text: search), actions: actions)
                .searchable(
                    text: $search, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Zoeken", bundle: .module))
                .navigationDestination(for: LibraryRoute.self) { route in
                    LibraryPage(model: model, route: route, actions: actions)
                }
        }
        .onChange(of: path) { _, path in
            let selection = LibraryRoute.selection(of: path)
            if model.selection != selection { model.selection = selection }
        }
        .onChange(of: shown) {
            let followed = LibraryRoute.path(for: model.selection, from: path, in: .init(model))
            if followed != path { path = followed }
        }
    }
}

/// The root of the stack: the contexts (1a), or what the search finds (1c).
private struct LibraryRoot: View {
    @Bindable var model: AppModel
    let search: LibrarySearch
    let actions: LibraryActions
    @Environment(\.isSearching) private var isSearching

    var body: some View {
        List {
            if search.query.isEmpty {
                contexts
            } else {
                results
            }
        }
        .overlay {
            if !search.query.isEmpty, search.contexts.isEmpty {
                ContentUnavailableView.search(text: search.query)
            }
        }
        .navigationTitle(Text("Notulist", bundle: .module))
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { SettingsButton(actions: actions) }
            ToolbarItem(placement: .topBarTrailing) { ImportMenu(model: model) }
        }
        // Not while searching (1c).
        .safeAreaInset(edge: .bottom) {
            if !isSearching { RecordBar(model: model) }
        }
    }

    @ViewBuilder private var contexts: some View {
        Section {
            ForEach(model.sidebarContexts) { context in
                NavigationLink(value: LibraryRoute.context(context.id)) {
                    LabeledContent {
                        HStack(spacing: 6) {
                            if model.inCloud(context) { CloudIcon() }
                            Text(verbatim: "\(model.recordings(in: context.id).count)").monospacedDigit()
                        }
                    } label: {
                        Label { Text(verbatim: context.name).lineLimit(1) } icon: { Image(systemName: "folder") }
                    }
                }
                .contextMenu { ContextActions(model: model, context: context, actions: actions) }
            }
        }
        Section {
            Button { actions.newContext() } label: {
                Label { Text("Nieuwe context", bundle: .module) } icon: { Image(systemName: "plus") }
            }
        } footer: {
            // Neither is true with sync off and copies still in iCloud.
            if model.staysHere || model.syncOutline.isOn {
                PrivacyLabel(inCloud: !model.staysHere)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
            }
        }
    }

    /// By context: its recordings the search finds; a context found with none, itself.
    @ViewBuilder private var results: some View {
        ForEach(search.contexts) { context in
            Section {
                let found = search.visible(in: context)
                if found.isEmpty {
                    NavigationLink(value: LibraryRoute.context(context.id)) {
                        Label { Text(verbatim: context.name).lineLimit(1) } icon: { Image(systemName: "folder") }
                    }
                }
                ForEach(found) { r in RecordingLink(model: model, recording: r, actions: actions) }
            } header: {
                Text(verbatim: context.name)
            }
        }
    }
}

/// A page pushed on the stack.
private struct LibraryPage: View {
    let model: AppModel
    let route: LibraryRoute
    let actions: LibraryActions

    var body: some View {
        switch route {
        case .context(let id):
            ContextPage(model: model, contextId: id, actions: actions)
        case .recording(let id):
            if let recording = model.recording(id) {
                RecordingDetailView(model: model, recording: recording)
                    .modifier(FileDrop(model: model, documents: LibraryView.documentsTarget(for: recording)))
                    .id(recording.id)
            }
        case .wordList(let id):
            WordListScreen(model: model, contextId: id)
        case .word(let context, let term):
            WordEditor(model: model, target: .context(context), termId: term)
        }
    }
}

/// A context's page (1b): its word list and language, then its recordings.
private struct ContextPage: View {
    @Bindable var model: AppModel
    let contextId: UUID
    let actions: LibraryActions
    @Environment(\.undoManager) private var undo

    var body: some View {
        if let context = model.context(contextId) {
            List {
                Section {
                    NavigationLink(value: LibraryRoute.wordList(context.id)) {
                        LabeledContent {
                            Text("\(context.terms.count) woorden", bundle: .module)
                        } label: {
                            Label { Text("Woordenlijst", bundle: .module) } icon: { Image(systemName: "book") }
                        }
                    }
                    Picker(selection: Binding(
                        get: { context.language },
                        set: { model.setLanguage($0, of: context.id, undo: undo) }
                    )) {
                        Text("Nederlands", bundle: .module).tag(SpokenLanguage.nl)
                        Text("Engels", bundle: .module).tag(SpokenLanguage.en)
                    } label: {
                        Label { Text("Taal", bundle: .module) } icon: { Image(systemName: "character.bubble") }
                    }
                    .pickerStyle(.menu)
                }
                if model.offersSync { ContextPrivacySection(model: model, context: context) }
                Section {
                    let recordings = model.recordings(in: context.id)
                    if recordings.isEmpty {
                        Text("Nog geen opnames", bundle: .module).foregroundStyle(.secondary)
                    }
                    ForEach(recordings) { r in RecordingLink(model: model, recording: r, actions: actions) }
                } header: {
                    Text("Opnames", bundle: .module)
                }
            }
            .navigationTitle(Text(verbatim: context.name))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { ImportMenu(model: model) }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ContextActions(model: model, context: context, actions: actions)
                    } label: {
                        Label { Text("Meer", bundle: .module) } icon: { Image(systemName: "ellipsis.circle") }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { RecordBar(model: model) }
            .modifier(FileDrop(model: model, documents: .context(context.id), context: context.id))
        }
    }
}

/// A recording in a list of the stack, opening its transcript.
private struct RecordingLink: View {
    let model: AppModel
    let recording: Recording
    let actions: LibraryActions

    var body: some View {
        NavigationLink(value: LibraryRoute.recording(recording.id)) {
            RecordingRow(
                recording: recording, progress: model.importProgress[recording.id],
                queued: model.queue.contains(recording.id),
                live: model.active?.id == recording.id ? model.active : nil)
        }
        .modifier(RecordingActionsMenu(model: model, recording: recording, actions: actions))
    }
}

/// A recording's actions in the iOS lists (1b, and the iPad's sidebar): a long press gives
/// "Naam wijzigen…", "Verplaatsen naar ▸" and "Verwijderen…"; a swipe to the left "Verwijderen".
/// Both ask before deleting.
struct RecordingActionsMenu: ViewModifier {
    let model: AppModel
    let recording: Recording
    let actions: LibraryActions

    func body(content: Content) -> some View {
        content
            .contextMenu { RecordingActions(model: model, recording: recording, actions: actions) }
            // Not the destructive role: that takes the row away before the question is answered.
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if RecordingActions.canDelete(recording, in: model) {
                    // Text, not a Label: a swipe button shows only a Label's icon.
                    Button { actions.delete(recording) } label: { Text("Verwijderen", bundle: .module) }
                    .tint(.red)
                }
            }
    }
}

/// "Naam wijzigen…", "Verplaatsen naar ▸" and "Verwijderen…": a recording's menu in the lists
/// (a long press) and under "Meer" on its transcript (mockups-ios 3a).
struct RecordingActions: View {
    let model: AppModel
    let recording: Recording
    let actions: LibraryActions
    @Environment(\.undoManager) private var undo

    /// Not while it is recorded or finished: its files are still being written.
    static func canDelete(_ recording: Recording, in model: AppModel) -> Bool {
        model.active?.id != recording.id
    }

    var body: some View {
        let damaged = recording.isDamaged == true
        Button { actions.rename(recording) } label: {
            Label { Text("Naam wijzigen…", bundle: .module) } icon: { Image(systemName: "pencil") }
        }
        .disabled(damaged)
        Picker(selection: Binding(
            get: { model.context(of: recording).id },
            set: { model.moveRecording(recording.id, to: $0, undo: undo) }
        )) {
            ForEach(model.sidebarContexts) { context in
                ContextChoice(model: model, context: context).tag(context.id)
            }
        } label: {
            Label { Text("Verplaatsen naar", bundle: .module) } icon: { Image(systemName: "folder") }
        }
        .pickerStyle(.menu)
        .disabled(damaged)
        if model.offersSync { RecordingPrivacyPicker(model: model, recording: recording) }
        Button(role: .destructive) { actions.delete(recording) } label: {
            Label { Text("Verwijderen…", bundle: .module) } icon: { Image(systemName: "trash") }
        }
        .disabled(!Self.canDelete(recording, in: model))
    }
}

private struct LibraryActionsKey: EnvironmentKey {
    static var defaultValue: LibraryActions? { nil }
}

extension EnvironmentValues {
    /// The library's questions (a recording's new name, whether to delete it), for the pages it
    /// shows: ``LibraryView`` asks them.
    var libraryActions: LibraryActions? {
        get { self[LibraryActionsKey.self] }
        set { self[LibraryActionsKey.self] = newValue }
    }
}

/// A context's actions: by a long press in the lists, under "Meer" on its page.
struct ContextActions: View {
    let model: AppModel
    let context: RecordingContext
    let actions: LibraryActions

    var body: some View {
        Button { actions.renameContext(context) } label: {
            Label { Text("Naam wijzigen…", bundle: .module) } icon: { Image(systemName: "pencil") }
        }
        Button(role: .destructive) { model.confirmDeleteContext = context.id } label: {
            Label { Text("Context verwijderen…", bundle: .module) } icon: { Image(systemName: "trash") }
        }
        .disabled(!model.canDeleteContext(context.id))
    }
}

/// The gear: the settings, in a sheet.
struct SettingsButton: View {
    let actions: LibraryActions

    var body: some View {
        Button { actions.showSettings() } label: {
            Label { Text("Instellingen", bundle: .module) } icon: { Image(systemName: "gearshape") }
        }
    }
}

/// Importeren: a tap chooses sound files to import into the context shown; a long press also
/// gives "Import voorbereiden…".
private struct ImportMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button { model.importRequest = .now } label: {
                Label { Text("Importeren…", bundle: .module) } icon: { Image(systemName: "square.and.arrow.down") }
            }
            Button { model.importRequest = .prepare } label: {
                Label { Text("Import voorbereiden…", bundle: .module) } icon: { Image(systemName: "checklist") }
            }
        } label: {
            Label { Text("Importeren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.down") }
        } primaryAction: {
            model.importRequest = .now
        }
    }
}

/// The record button at the bottom of the library (1a, 1b): a tap records at once in the context
/// shown (at the root: the one used last); a long press also gives "Opname voorbereiden…" (1d).
private struct RecordBar: View {
    let model: AppModel

    var body: some View {
        let name = model.currentContext.name
        VStack(spacing: 5) {
            Menu {
                Button { record() } label: {
                    Label { Text("Opnemen in \(name)", bundle: .module) } icon: { Image(systemName: "mic") }
                }
                Button { model.prepareRecording(meeting: false) } label: {
                    Label { Text("Opname voorbereiden…", bundle: .module) } icon: { Image(systemName: "checklist") }
                }
            } label: {
                RecordButtonFace()
            } primaryAction: {
                record()
            }
            // "Opnemen in …" on top, as listed.
            .menuOrder(.fixed)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .disabled(!model.canRecord)
            .accessibilityLabel(Text("Opnemen in \(name)", bundle: .module))
            // A long press is hard with VoiceOver.
            .accessibilityAction(named: Text("Opname voorbereiden…", bundle: .module)) {
                model.prepareRecording(meeting: false)
            }
            Text("Opnemen in \(name)", bundle: .module)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func record() {
        Task { await model.startRecording() }
    }
}

/// A red disc in a ring.
private struct RecordButtonFace: View {
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        ZStack {
            Circle().strokeBorder(Color(uiColor: .systemGray3), lineWidth: 3)
            Circle().fill(.red).padding(7)
        }
        .frame(width: 64, height: 64)
        .opacity(isEnabled ? 1 : 0.4)
        .contentShape(Circle())
    }
}

/// What the iOS library shows over both layouts: the settings sheet, the questions for a context's
/// name, and the keys of an iPad's keyboard.
struct IOSLibrary: ViewModifier {
    let model: AppModel
    @Binding var showsSettings: Bool
    @Binding var namingContext: Bool
    @Binding var renamingContext: RecordingContext?
    @Binding var contextName: String
    @Environment(\.undoManager) private var undo

    func body(content: Content) -> some View {
        content
            // Mockup 5a: a sheet from below with a grabber on an iPhone, in the middle on an iPad.
            .sheet(isPresented: $showsSettings) {
                SettingsView(model: model)
                    .presentationDragIndicator(.visible)
                    .presentationSizing(.form)
            }
            .alert(Text("Nieuwe context", bundle: .module), isPresented: $namingContext) {
                TextField(text: $contextName) { Text("Naam van de context", bundle: .module) }
                Button { model.newContext(named: contextName, undo: undo) } label: { Text("Bewaren", bundle: .module) }
                    .disabled(contextName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
            }
            .alert(
                Text("Naam wijzigen", bundle: .module),
                isPresented: Binding(get: { renamingContext != nil }, set: { if !$0 { renamingContext = nil } }),
                presenting: renamingContext
            ) { context in
                TextField(text: $contextName) { Text("Naam van de context", bundle: .module) }
                Button { model.renameContext(context.id, to: contextName, undo: undo) } label: {
                    Text("Bewaren", bundle: .module)
                }
                Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
            }
            .background { LibraryKeys(model: model, settingsShown: showsSettings) }
    }
}

/// The Mac's keys on an iPad's keyboard (mockups-ios 7): ⌘R records, ⌘I imports, ⌘. stops (space
/// plays, in the player). Unseen buttons, so the keys work on every page; holding ⌘ lists them.
private struct LibraryKeys: View {
    let model: AppModel
    /// The settings sheet is up (its self-test may not run next to a recording).
    let settingsShown: Bool

    var body: some View {
        // Not under a sheet.
        let sheet = model.prepare != nil || settingsShown
        ZStack {
            Button { Task { await model.startRecording() } } label: {
                Text("Opnemen in \(model.currentContext.name)", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!model.canRecord || sheet)
            Button { model.importRequest = .now } label: { Text("Importeren…", bundle: .module) }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(sheet)
            Button { Task { await model.stopRecording() } } label: { Text("Stoppen", bundle: .module) }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(model.active == nil || model.active?.isStopping == true)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}
#endif
