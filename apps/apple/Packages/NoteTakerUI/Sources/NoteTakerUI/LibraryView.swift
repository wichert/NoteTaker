import SttKit
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Recordings in the sidebar, grouped by context; the selected recording or context on the right
/// (mockups 1 and 6). In a compact width on iOS, the iPhone's stack instead (``LibraryStack``,
/// mockups-ios 1a–1d); the iPad in a regular width keeps the Mac's layout (mockups-ios 7).
struct LibraryView: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var confirmDelete: Recording?
    /// The request the sound file panel was shown for (it is cleared before the files come).
    @State private var importing: AppModel.ImportRequest?
    /// The contexts shown open in the sidebar.
    @State private var expanded: Set<UUID> = []
    /// The recording being renamed from the sidebar, and the name typed so far.
    @State private var renaming: Recording?
    @State private var newTitle = ""
    @State private var dropTargeted = false
    #if os(iOS)
    @State private var showsSettings = false
    /// "Nieuwe context" in the iPhone's stack asks for the name first.
    @State private var namingContext = false
    /// The context being renamed, and the name typed so far (also the new context's).
    @State private var renamingContext: RecordingContext?
    @State private var typedContextName = ""
    /// The record screen's cover is up: from when it shows until it has finished closing.
    @State private var coverUp = false
    @Environment(\.libraryLayout) private var layout
    #endif
    @Environment(\.undoManager) private var undo

    static let importTypes: [UTType] = [.audio, .movie]

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    /// Where a click on Opnemen, Vergadering opnemen or Importeren puts the recording.
    private var contextName: String { model.currentContext.name }

    /// The context ``AppModel/confirmDeleteContext`` asks about, while it can be deleted.
    private var contextToDelete: RecordingContext? {
        guard let id = model.confirmDeleteContext, model.canDeleteContext(id) else { return nil }
        return model.context(id)
    }

    private var finder: LibrarySearch { LibrarySearch(model: model, text: search) }

    /// The context's recordings the search finds: all of them when the context itself matches.
    private func visible(in context: RecordingContext) -> [Recording] { finder.visible(in: context) }

    private var visibleContexts: [RecordingContext] { finder.contexts }

    /// Open while searching, so what is found shows.
    private func isExpanded(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { !query.isEmpty || expanded.contains(id) },
            set: { open in if open { expanded.insert(id) } else { expanded.remove(id) } })
    }

    var body: some View {
        library
        .fileImporter(
            isPresented: Binding(
                get: { model.importRequest != nil },
                set: { shown in
                    guard !shown else { return }
                    if let request = model.importRequest { importing = request }
                    model.importRequest = nil
                }),
            allowedContentTypes: Self.importTypes, allowsMultipleSelection: true
        ) { result in
            guard case .success(let urls) = result, let request = model.importRequest ?? importing else { return }
            switch request {
            case .now: add(urls)
            case .prepare: model.prepareImport(urls)
            }
        }
        // "Stukken toevoegen…" (the context page, the recording screen); the sheet has its own.
        // On a view of its own, so it doesn't clash with the sound import's file panel above, and
        // is there also while the sidebar is hidden.
        .background { Color.clear.modifier(DocumentImporter(model: model, active: model.prepare == nil)) }
        .sheet(item: $model.prepare, onDismiss: { model.prepareClosed() }) { request in
            PrepareSheet(model: model, request: request)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = importable(urls)
            add(files)
            return !files.isEmpty
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .confirmationDialog(
            Text("„\(confirmDelete?.title ?? "")” verwijderen?", bundle: .module),
            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
            titleVisibility: .questionTitle,
            presenting: confirmDelete
        ) { r in
            Button(role: .destructive) {
                Task { await model.delete(r.id) }
            } label: { Text("Verwijderen", bundle: .module) }
        } message: { r in
            let here = String(localized: "De opname en het verslag gaan naar de prullenmand.", bundle: .module)
            switch model.reachOfDeleting(r) {
            case .onlyHere: Text(verbatim: here)
            case .everywhere:
                Text("De opname verdwijnt ook van je andere apparaten. Op je Macs gaat hij naar de prullenmand.", bundle: .module)
            case .everywhereLater:
                Text(verbatim: here + " " + String(localized: "Zodra synchroniseren weer aanstaat, verdwijnt hij ook van je andere apparaten.", bundle: .module))
            }
        }
        // The context's, from the sidebar or the Archief menu (mockup 10).
        .confirmationDialog(
            Text("„\(contextToDelete?.name ?? "")” verwijderen?", bundle: .module),
            isPresented: Binding(
                get: { contextToDelete != nil }, set: { if !$0 { model.confirmDeleteContext = nil } }),
            titleVisibility: .questionTitle,
            presenting: contextToDelete
        ) { context in
            let count = model.recordings(in: context.id).count
            Button(role: .destructive) {
                Task { await model.deleteContext(context.id) }
            } label: {
                if count == 0 {
                    Text("Verwijderen", bundle: .module)
                } else {
                    Text("\(count) opnames verwijderen", bundle: .module)
                }
            }
        } message: { context in
            Text(verbatim: deleteMessage(context))
        }
        .alert(
            Text("Naam wijzigen", bundle: .module),
            isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
            presenting: renaming
        ) { r in
            TextField(text: $newTitle) { Text("Naam van de opname", bundle: .module) }
            Button { model.rename(r.id, to: newTitle, undo: undo) } label: { Text("Bewaren", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
        }
        .alert(
            Text("Notulist mag de microfoon niet gebruiken", bundle: .module),
            isPresented: Binding(
                get: { model.microphoneDenied },
                set: {
                    model.microphoneDenied = $0
                    if !$0 { Task { model.messageClosed() } }
                })
        ) {
            Button { openMicrophoneSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Niet nu", bundle: .module) }
        } message: {
            Text("Zet Notulist aan bij Privacy en beveiliging › Microfoon.", bundle: .module)
        }
        .alert(Text("Er is weinig ruimte op deze Mac", bundle: .module), isPresented: $model.lowSpaceWarning) {
            // Also a prepared start the question interrupted (D34).
            Button { Task { await model.startRecording(meeting: model.lowSpaceForMeeting, anyway: true) } } label: { Text("Toch opnemen", bundle: .module) }
            Button(role: .cancel) { model.cancelPendingStart() } label: { Text("Annuleren", bundle: .module) }
        } message: {
            Text("Een opname van een uur heeft ongeveer 250 MB nodig. Maak ruimte vrij, of neem korter op.", bundle: .module)
        }
        .modifier(SyncQuestions(model: model, shown: { !settingsShown && model.prepare == nil }))
        // On iOS from the record screen while that is over the library (they come during it), and
        // here only once it has finished closing: never on a cover that is going away.
        .modifier(RecordingAlerts(model: model, shown: { !alertsOnTheRecordScreen && !settingsShown }))

        #if os(iOS)
        .fullScreenCover(
            isPresented: Binding(get: { recordScreenShown }, set: { _ in }), onDismiss: { coverUp = false }
        ) {
            RecordScreen(model: model)
        }
        // From the moment it is asked for, not once it has appeared: an alert from a start that
        // fails while the cover is still coming up waits for the cover to have gone.
        .onChange(of: recordScreenShown, initial: true) { _, shown in
            if shown {
                coverUp = true
            } else {
                // In case it never came up (no dismissal to tell): longer than a cover's closing.
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    if !recordScreenShown { coverUp = false }
                }
            }
        }
        .modifier(IOSLibrary(
            model: model, showsSettings: $showsSettings, namingContext: $namingContext,
            renamingContext: $renamingContext, contextName: $typedContextName))
        .onChange(of: layout, initial: true) { _, layout in
            // On the iPhone the list stays where it is after an import (ADR 0011).
            model.selectsNewImports = layout == .split
        }
        #endif
    }

    /// The settings lie over the library (iOS): the questions about sync are asked there.
    private var settingsShown: Bool {
        #if os(iOS)
        showsSettings
        #else
        false
        #endif
    }

    /// Whether the record screen lies over the library (mockups-ios 2a): while recording, in the
    /// iPhone's stack. It closes at Stop (or when it fails), and the transcript shows (2c).
    private var recordScreenShown: Bool {
        #if os(iOS)
        layout == .stack && model.active.map { !$0.isStopping } == true
        #else
        false
        #endif
    }

    /// Whether the recording's alerts are the record screen's, not the library's: while it is
    /// shown, and until its cover has finished closing.
    private var alertsOnTheRecordScreen: Bool {
        #if os(iOS)
        recordScreenShown || coverUp
        #else
        false
        #endif
    }

    /// The iPhone's stack in a compact width on iOS, else the Mac's split view.
    @ViewBuilder private var library: some View {
        #if os(iOS)
        Group {
            if layout == .stack {
                LibraryStack(model: model, search: $search, actions: actions)
            } else {
                splitView
            }
        }
        // For "Meer" on a recording's page (mockups-ios 3a).
        .environment(\.libraryActions, actions)
        #else
        splitView
        #endif
    }

    #if os(iOS)
    /// What the rows and pages of the iOS library ask this view to do (its questions are here).
    private var actions: LibraryActions {
        LibraryActions(
            rename: { r in
                newTitle = r.title
                renaming = r
            },
            delete: { r in confirmDelete = r },
            renameContext: { context in
                typedContextName = context.name
                renamingContext = context
            },
            newContext: {
                if layout == .stack {
                    typedContextName = ""
                    namingContext = true
                } else {
                    model.newContext(undo: undo)
                }
            },
            showSettings: { showsSettings = true })
    }
    #endif

    /// The Mac's layout, also the iPad's in a regular width: contexts and their recordings in the
    /// sidebar, the selection on the right.
    private var splitView: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                ForEach(visibleContexts) { context in
                    DisclosureGroup(isExpanded: isExpanded(context.id)) {
                        ForEach(visible(in: context)) { r in recordingRow(r) }
                    } label: {
                        contextLabel(context)
                    }
                }
                Button { model.newContext(undo: undo) } label: {
                    Label { Text("Nieuwe context", bundle: .module) } icon: { Image(systemName: "plus") }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }
            .searchable(text: $search, placement: .sidebar, prompt: Text("Zoeken", bundle: .module))
            .navigationSplitViewColumnWidth(min: 210, ideal: 250)
            #if os(iOS)
            // The gear above the sidebar (mockups-ios 7).
            .navigationTitle(Text("Notulist", bundle: .module))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { SettingsButton(actions: actions) }
            }
            #endif
            .onDeleteKey {
                guard let id = model.selection else { return }
                if model.context(id) != nil {
                    if model.canDeleteContext(id) { model.confirmDeleteContext = id }
                } else {
                    confirmDelete = model.recording(id)
                }
            }
            .onAppear { expanded.insert(model.currentContext.id) }
            .onChange(of: model.selection) { _, id in
                // A recording chosen elsewhere (a new one, an import) shows in its open context.
                if let id, let r = model.recording(id) { expanded.insert(model.context(of: r).id) }
            }
        } detail: {
            detail
            #if os(iOS)
            // On the iPad the window's toolbar is the detail column's (mockups-ios 7).
            .toolbar { recordAndImport }
            #endif
        }
        #if os(macOS)
        .toolbar { recordAndImport }
        #endif
    }

    /// What the split view shows on the right.
    @ViewBuilder private var detail: some View {
        if let id = model.selection, let recording = model.recording(id) {
            RecordingDetailView(model: model, recording: recording)
                // Documents dropped here go on its own list (the recording screen has its own drop).
                .modifier(FileDrop(model: model, documents: Self.documentsTarget(for: recording)))
                .id(recording.id)
        } else if let id = model.selection, let context = model.context(id) {
            ContextView(model: model, context: context)
                .modifier(FileDrop(model: model, documents: .context(context.id), context: context.id))
                .id(context.id)
        } else if model.recordings.isEmpty {
            ContentUnavailableView {
                Label { Text("Nog geen opnames", bundle: .module) } icon: { Image(systemName: "waveform") }
            } description: {
                Text("Neem een gesprek op, of sleep een geluidsbestand hierheen.", bundle: .module)
            } actions: {
                Button { Task { await model.startRecording() } } label: { Text("Opnemen", bundle: .module) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canRecord)
                if model.canRecordMeetings {
                    Button { Task { await model.startRecording(meeting: true) } } label: {
                        Text("Vergadering opnemen", bundle: .module)
                    }
                    .disabled(!model.canRecord)
                }
                Button { model.importRequest = .now } label: { Text("Importeren…", bundle: .module) }
            }
        } else {
            ContentUnavailableView {
                Label { Text("Kies een opname", bundle: .module) } icon: { Image(systemName: "text.alignleft") }
            }
        }
    }

    /// Opnemen, Vergadering opnemen and Importeren in the toolbar.
    @ToolbarContentBuilder private var recordAndImport: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            if let active = model.active {
                Button { Task { await model.stopRecording() } } label: {
                    #if os(iOS)
                    ToolbarLabel(title: Text("Stoppen", bundle: .module), icon: "stop.fill")
                    #else
                    Label { Text("Stoppen", bundle: .module) } icon: { Image(systemName: "stop.fill") }
                    #endif
                }
                .help(Text("De opname stoppen", bundle: .module))
                .disabled(active.isStopping)
            } else {
                // A click records at once; the arrow has the second way: prepare it first
                // (mockup 6). The keys are in the Archief menu (LibraryCommands).
                Menu {
                    Button { Task { await model.startRecording() } } label: {
                        Text("Opnemen in \(contextName)", bundle: .module)
                    }
                    Button { model.prepareRecording(meeting: false) } label: {
                        Text("Opname voorbereiden…", bundle: .module)
                    }
                } label: {
                    #if os(iOS)
                    ToolbarLabel(title: Text("Opnemen", bundle: .module), icon: "record.circle")
                    #else
                    Label { Text("Opnemen", bundle: .module) } icon: { Image(systemName: "record.circle") }
                    #endif
                } primaryAction: {
                    Task { await model.startRecording() }
                }
                .help(Text("Een gesprek opnemen in \(contextName)", bundle: .module))
                .disabled(!model.canRecord)
                #if os(iOS)
                // With its title on the iPad, as on the Mac (mockups-ios 7), and red as on the iPhone.
                .buttonStyle(.borderedProminent)
                .tint(.red)
                #endif
            }
        }
        ToolbarItem(placement: .primaryAction) {
            if model.active == nil, model.canRecordMeetings {
                Menu {
                    Button { Task { await model.startRecording(meeting: true) } } label: {
                        Text("Vergadering opnemen in \(contextName)", bundle: .module)
                    }
                    Button { model.prepareRecording(meeting: true) } label: {
                        Text("Vergadering voorbereiden…", bundle: .module)
                    }
                } label: {
                    Label { Text("Vergadering opnemen", bundle: .module) } icon: { Image(systemName: "person.2.wave.2") }
                } primaryAction: {
                    Task { await model.startRecording(meeting: true) }
                }
                .help(Text("Een online vergadering op deze Mac opnemen in \(contextName)", bundle: .module))
                .disabled(!model.canRecord)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button { model.importRequest = .now } label: { Text("Importeren…", bundle: .module) }
                Button { model.importRequest = .prepare } label: { Text("Import voorbereiden…", bundle: .module) }
            } label: {
                #if os(iOS)
                ToolbarLabel(title: Text("Importeren", bundle: .module), icon: "square.and.arrow.down")
                #else
                Label { Text("Importeren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.down") }
                #endif
            } primaryAction: {
                model.importRequest = .now
            }
            .help(Text("Een geluids- of videobestand uitschrijven in \(contextName)", bundle: .module))
        }
    }

    private func openMicrophoneSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        #elseif os(iOS)
        // The app's own page in Settings, where the microphone switch is.
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    private func add(_ urls: [URL], context: UUID? = nil) {
        guard !urls.isEmpty else { return }
        Task { await model.importFiles(urls, context: context) }
    }

    /// The sound and video files among `urls`.
    private func importable(_ urls: [URL]) -> [URL] { urls.filter(Self.isImportable) }

    /// Dropped files: sound and video are imported into `context` (else the current one), other
    /// files are read as documents for `documents` (none: not taken). Links are not taken: a
    /// document is read on this Mac. Whether anything was taken.
    static func drop(_ urls: [URL], on model: AppModel, documents: AppModel.WordTarget?, context: UUID? = nil) -> Bool {
        let files = urls.filter(\.isFileURL)
        let sound = files.filter(isImportable)
        let others = documents == nil ? [] : files.filter { !isImportable($0) }
        if let documents, !others.isEmpty { model.addDocuments(others, to: documents) }
        if !sound.isEmpty { Task { await model.importFiles(sound, context: context) } }
        return !sound.isEmpty || !others.isEmpty
    }

    static func isImportable(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return importTypes.contains { type.conforms(to: $0) }
    }

    /// Whose list documents dropped on a recording's page go on: its own, unless it is damaged.
    /// None on iOS, where no words are added after a recording in version 1 (ADR 0011); sound
    /// files dropped there are still imported.
    static func documentsTarget(for recording: Recording) -> AppModel.WordTarget? {
        #if os(iOS)
        nil
        #else
        recording.isDamaged == true ? nil : .recording(recording.id)
        #endif
    }

    private func recordingRow(_ r: Recording) -> some View {
        RecordingRow(
            recording: r, progress: model.importProgress[r.id], queued: model.queue.contains(r.id),
            live: model.active?.id == r.id ? model.active : nil)
            .tag(r.id)
            #if os(macOS)
            .contextMenu {
                Button {
                    newTitle = r.title
                    renaming = r
                } label: {
                    Text("Naam wijzigen…", bundle: .module)
                }
                .disabled(r.isDamaged == true)
                if model.offersSync { RecordingPrivacyPicker(model: model, recording: r) }
                Button(role: .destructive) { confirmDelete = r } label: {
                    Text("Verwijderen…", bundle: .module)
                }
            }
            #else
            .modifier(RecordingActionsMenu(model: model, recording: r, actions: actions))
            #endif
    }

    /// The context's name, with its number of recordings while it is closed. Files dropped on it
    /// are imported into it.
    private func contextLabel(_ context: RecordingContext) -> some View {
        HStack {
            Label { Text(verbatim: context.name).lineLimit(1) } icon: { Image(systemName: "folder") }
            Spacer()
            if model.inCloud(context) { CloudIcon() }
            if !isExpanded(context.id).wrappedValue {
                Text(verbatim: "\(model.recordings(in: context.id).count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .tag(context.id)
        #if os(macOS)
        .contextMenu {
            Button(role: .destructive) { model.confirmDeleteContext = context.id } label: {
                Text("Context verwijderen…", bundle: .module)
            }
            .disabled(!model.canDeleteContext(context.id))
        }
        #else
        // On iOS also "Naam wijzigen…", as in the iPhone's list (mockups-ios 1).
        .contextMenu { ContextActions(model: model, context: context, actions: actions) }
        #endif
        .dropDestination(for: URL.self) { urls, _ in
            return LibraryView.drop(urls, on: model, documents: .context(context.id), context: context.id)
        }
    }

    /// "De 12 opnames in deze context gaan naar de prullenmand. De woordenlijst van Zuidrand wordt
    /// verwijderd." (mockup 10); the first sentence only when it has recordings.
    private func deleteMessage(_ context: RecordingContext) -> String {
        let count = model.recordings(in: context.id).count
        let list = String(localized: "De woordenlijst van \(context.name) wordt verwijderd.", bundle: .module)
        let elsewhere = switch model.reachOfDeleting(context) {
        case .onlyHere: ""
        case .everywhere: " " + String(localized: "Wat synchroniseert, verdwijnt ook van je andere apparaten.", bundle: .module)
        case .everywhereLater: " " + String(localized: "Wat in iCloud staat, verdwijnt ook van je andere apparaten zodra synchroniseren weer aanstaat.", bundle: .module)
        }
        guard count > 0 else { return list + elsewhere }
        return String(localized: "De \(count) opnames in deze context gaan naar de prullenmand.", bundle: .module) + " " + list + elsewhere
    }
}

struct RecordingRow: View {
    let recording: Recording
    let progress: Double?
    let queued: Bool
    let live: ActiveRecording?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                if recording.isDamaged == true {
                    Text("Onleesbare opname", bundle: .module)
                } else {
                    Text(recording.title)
                }
            }
            .lineLimit(1)
            Group {
                switch recording.state {
                case .importing:
                    if let progress {
                        #if os(iOS)
                        Self.working(String(localized: "Wordt uitgeschreven", bundle: .module), progress: progress)
                        #else
                        HStack(spacing: 6) {
                            ProgressView(value: progress).controlSize(.mini).frame(width: 60)
                            Text("Wordt uitgeschreven", bundle: .module)
                        }
                        #endif
                    } else {
                        Text(queued ? "In de wachtrij" : "Wordt uitgeschreven", bundle: .module)
                    }
                case .recording:
                    if let live {
                        #if os(iOS)
                        if live.isStopping {
                            // After Stop (mockups-ios 2c): the whole final pass's progress, as the
                            // system's; the row doesn't name the step, so it never goes back.
                            Self.working(String(localized: "Wordt afgerond", bundle: .module), progress: live.overallFinishingProgress)
                        } else {
                            Self.clock(live)
                        }
                        #else
                        HStack(spacing: 5) {
                            Circle().fill(.red).frame(width: 7, height: 7)
                            Text(verbatim: Formatting.clock(live.status.duration)).monospacedDigit()
                        }
                        #endif
                    } else if let progress {
                        #if os(iOS)
                        Self.working(String(localized: "Wordt afgerond", bundle: .module), progress: progress)
                        #else
                        HStack(spacing: 6) {
                            ProgressView(value: progress).controlSize(.mini).frame(width: 60)
                            Text("Wordt afgerond", bundle: .module)
                        }
                        #endif
                    } else if queued {
                        Text("In de wachtrij", bundle: .module)
                    } else {
                        Text("Onderbroken", bundle: .module).foregroundStyle(.orange)
                    }
                case .failed:
                    Text("Niet gelukt", bundle: .module).foregroundStyle(.red)
                case .ready:
                    Text(verbatim: "\(Formatting.day(recording.createdAt)) · \(Formatting.length(recording.duration))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    #if os(iOS)
    /// The time recorded so far, after a red dot.
    static func clock(_ live: ActiveRecording) -> some View {
        HStack(spacing: 5) {
            Circle().fill(.red).frame(width: 7, height: 7)
            Text(verbatim: Formatting.clock(live.status.duration)).monospacedDigit()
        }
    }

    /// A spinner and what is being done, with how far it is ("Wordt uitgeschreven · 40%",
    /// mockups-ios 1b).
    static func working(_ what: String, progress: Double?) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(verbatim: subtitle(what, progress: progress))
        }
    }
    #endif

    /// "Wordt uitgeschreven · 40%"; without a progress, the text alone.
    static func subtitle(_ what: String, progress: Double?) -> String {
        guard let progress else { return what }
        return "\(what) · \(progress.formatted(.percent.precision(.fractionLength(0))))"
    }
}

/// The messages that can come while recording: they are shown over the record screen while that
/// is up (iOS), else over the library (`shown`).
struct RecordingAlerts: ViewModifier {
    @Bindable var model: AppModel
    /// Whether this view shows them now. Asked when it is closed too: an alert taken away with
    /// its view (the record screen closing) leaves the message for the other one.
    var shown: () -> Bool = { true }

    func body(content: Content) -> some View {
        content
            .alert(
                Text("Niet bewaard", bundle: .module),
                isPresented: Binding(
                    get: { shown() && model.saveError != nil }, set: { if !$0, shown() { model.saveError = nil } })
            ) {
                Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
            } message: {
                Text(model.saveError ?? "")
            }
            // A document that could not be read, named in the title ("Kon notulen.pdf niet lezen").
            .alert(
                Text(verbatim: model.documentError ?? ""),
                isPresented: Binding(
                    get: { shown() && model.documentError != nil },
                    set: { if !$0, shown() { model.documentError = nil } })
            ) {
                Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
            }
            .alert(
                Text("Opnemen", bundle: .module),
                isPresented: Binding(
                    get: { shown() && model.recordingError != nil },
                    set: {
                        if !$0, shown() {
                            model.recordingError = nil
                            Task { model.messageClosed() }
                        }
                    })
            ) {
                Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
            } message: {
                Text(model.recordingError ?? "")
            }
            // Another device of the person records already (mockups-sync 5).
            .alert(
                Text("\(model.otherRecorder ?? "") neemt al op", bundle: .module),
                isPresented: Binding(
                    get: { shown() && model.otherRecorder != nil },
                    set: {
                        if !$0, shown() {
                            model.otherRecorder = nil
                            Task { model.messageClosed() }
                        }
                    })
            ) {
                Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
            } message: {
                Text("Stop daar eerst. Dan kun je hier opnemen.", bundle: .module)
            }
    }
}

#if os(iOS)
/// The record screen over the library (mockups-ios 2a, 2b): it can't be closed but by Stop.
private struct RecordScreen: View {
    let model: AppModel

    var body: some View {
        Group {
            if let active = model.active {
                RecordingView(model: model, active: active)
            } else {
                Color.clear
            }
        }
        // Not once it stops: the cover closes then, and the library shows what came after.
        .modifier(RecordingAlerts(model: model, shown: { model.active.map { !$0.isStopping } == true }))
    }
}
#endif

/// Files dropped on a page: see ``LibraryView/drop(_:on:documents:context:)``, with the library's
/// drop frame.
struct FileDrop: ViewModifier {
    let model: AppModel
    var documents: AppModel.WordTarget?
    var context: UUID?
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                LibraryView.drop(urls, on: model, documents: documents, context: context)
            } isTargeted: { targeted = $0 }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.tint, lineWidth: 3)
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
    }
}

#if os(iOS)
/// A toolbar button's icon and title side by side, as on the Mac (mockups-ios 7): an iPad toolbar
/// shows only the icon of a `Label`.
struct ToolbarLabel: View {
    let title: Text
    let icon: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            title
        }
    }
}
#endif
