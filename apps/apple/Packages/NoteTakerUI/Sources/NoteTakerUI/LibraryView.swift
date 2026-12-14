import SttKit
import SwiftUI
import UniformTypeIdentifiers

/// Recordings in the sidebar, the selected one on the right (mockup 1).
struct LibraryView: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var importing = false
    @State private var confirmDelete: Recording?
    /// The recording being renamed from the sidebar, and the name typed so far.
    @State private var renaming: Recording?
    @State private var newTitle = ""
    @State private var dropTargeted = false
    @Environment(\.undoManager) private var undo

    static let importTypes: [UTType] = [.audio, .movie]

    private var query: String { search.trimmingCharacters(in: .whitespaces) }

    private var visible: [Recording] {
        guard !query.isEmpty else { return model.recordings }
        return model.recordings.filter { $0.title.localizedStandardContains(query) }
    }

    private var visibleWordLists: [WordList] {
        guard !query.isEmpty else { return model.wordLists }
        return model.wordLists.filter { list in
            list.title.localizedStandardContains(query) || list.terms.contains { $0.text.localizedStandardContains(query) }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    ForEach(visible) { r in
                        RecordingRow(
                            recording: r, progress: model.importProgress[r.id], queued: model.queue.contains(r.id),
                            live: model.active?.id == r.id ? model.active : nil)
                            .tag(r.id)
                            .contextMenu {
                                Button {
                                    newTitle = r.title
                                    renaming = r
                                } label: {
                                    Text("Naam wijzigen…", bundle: .module)
                                }
                                .disabled(r.isDamaged == true)
                                Button(role: .destructive) { confirmDelete = r } label: {
                                    Text("Verwijderen…", bundle: .module)
                                }
                            }
                    }
                } header: {
                    Text("Opnames", bundle: .module)
                }
                Section {
                    ForEach(visibleWordLists) { list in
                        Label {
                            Text(list.title).lineLimit(1)
                                .foregroundStyle(list.inUse ? .primary : .secondary)
                        } icon: {
                            Image(systemName: "character.book.closed")
                        }
                        .tag(list.id)
                        .help(list.inUse ? Text("Wordt gebruikt bij nieuwe opnames", bundle: .module) : Text("Staat uit", bundle: .module))
                        .contextMenu {
                            Button(role: .destructive) { model.deleteWordList(list.id, undo: undo) } label: {
                                Text("Verwijderen", bundle: .module)
                            }
                        }
                    }
                    Button { model.newWordList(undo: undo) } label: {
                        Label { Text("Nieuwe woordenlijst", bundle: .module) } icon: { Image(systemName: "plus") }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                } header: {
                    Text("Woordenlijsten", bundle: .module)
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: Text("Zoeken", bundle: .module))
            .navigationSplitViewColumnWidth(min: 210, ideal: 250)
            .onDeleteCommand {
                guard let id = model.selection else { return }
                if model.wordList(id) != nil {
                    model.deleteWordList(id, undo: undo)
                } else {
                    confirmDelete = model.recording(id)
                }
            }
        } detail: {
            if let id = model.selection, let recording = model.recording(id) {
                RecordingDetailView(model: model, recording: recording)
                    .id(recording.id)
            } else if let id = model.selection, let list = model.wordList(id) {
                WordListView(model: model, list: list)
                    .id(list.id)
            } else if model.recordings.isEmpty {
                ContentUnavailableView {
                    Label { Text("Nog geen opnames", bundle: .module) } icon: { Image(systemName: "waveform") }
                } description: {
                    Text("Neem een gesprek op, of sleep een geluidsbestand hierheen.", bundle: .module)
                } actions: {
                    Button { Task { await model.startRecording() } } label: { Text("Opnemen", bundle: .module) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canRecord)
                    Button { Task { await model.startRecording(meeting: true) } } label: {
                        Text("Vergadering opnemen", bundle: .module)
                    }
                    .disabled(!model.canRecord)
                    Button { importing = true } label: { Text("Importeren…", bundle: .module) }
                }
            } else {
                ContentUnavailableView {
                    Label { Text("Kies een opname", bundle: .module) } icon: { Image(systemName: "text.alignleft") }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let active = model.active {
                    Button { Task { await model.stopRecording() } } label: {
                        Label { Text("Stoppen", bundle: .module) } icon: { Image(systemName: "stop.fill") }
                    }
                    .help(Text("De opname stoppen", bundle: .module))
                    .disabled(active.isStopping)
                } else {
                    Button { Task { await model.startRecording() } } label: {
                        Label { Text("Opnemen", bundle: .module) } icon: { Image(systemName: "record.circle") }
                    }
                    .help(Text("Een gesprek opnemen en uitschrijven", bundle: .module))
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!model.canRecord)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if model.active == nil {
                    Button { Task { await model.startRecording(meeting: true) } } label: {
                        Label { Text("Vergadering opnemen", bundle: .module) } icon: { Image(systemName: "person.2.wave.2") }
                    }
                    .help(Text("Een online vergadering op deze Mac opnemen: je eigen stem en wat de anderen zeggen", bundle: .module))
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canRecord)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { importing = true } label: {
                    Label { Text("Importeren", bundle: .module) } icon: { Image(systemName: "square.and.arrow.down") }
                }
                .help(Text("Een geluids- of videobestand uitschrijven", bundle: .module))
                .keyboardShortcut("i", modifiers: .command)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { add(urls) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter { url in
                guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
                return Self.importTypes.contains { type.conforms(to: $0) }
            }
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
            presenting: confirmDelete
        ) { r in
            Button(role: .destructive) {
                Task { await model.delete(r.id) }
            } label: { Text("Verwijderen", bundle: .module) }
        } message: { _ in
            Text("De opname en het verslag gaan naar de prullenmand.", bundle: .module)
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
        .alert(Text("Notulist mag de microfoon niet gebruiken", bundle: .module), isPresented: $model.microphoneDenied) {
            Button { openMicrophoneSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Niet nu", bundle: .module) }
        } message: {
            Text("Zet Notulist aan bij Privacy en beveiliging › Microfoon.", bundle: .module)
        }
        .alert(
            Text("Niet bewaard", bundle: .module),
            isPresented: Binding(get: { model.saveError != nil }, set: { if !$0 { model.saveError = nil } })
        ) {
            Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
        } message: {
            Text(model.saveError ?? "")
        }
        .alert(Text("Er is weinig ruimte op deze Mac", bundle: .module), isPresented: $model.lowSpaceWarning) {
            Button { Task { await model.startRecording(meeting: model.lowSpaceForMeeting, anyway: true) } } label: { Text("Toch opnemen", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
        } message: {
            Text("Een opname van een uur heeft ongeveer 250 MB nodig. Maak ruimte vrij, of neem korter op.", bundle: .module)
        }
        .alert(
            Text("Opnemen", bundle: .module),
            isPresented: Binding(get: { model.recordingError != nil }, set: { if !$0 { model.recordingError = nil } })
        ) {
            Button(role: .cancel) {} label: { Text("OK", bundle: .module) }
        } message: {
            Text(model.recordingError ?? "")
        }
    }

    private func openMicrophoneSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    private func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { await model.importFiles(urls) }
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
                        HStack(spacing: 6) {
                            ProgressView(value: progress).controlSize(.mini).frame(width: 60)
                            Text("Wordt uitgeschreven", bundle: .module)
                        }
                    } else {
                        Text(queued ? "In de wachtrij" : "Wordt uitgeschreven", bundle: .module)
                    }
                case .recording:
                    if let live {
                        HStack(spacing: 5) {
                            Circle().fill(.red).frame(width: 7, height: 7)
                            Text(verbatim: Formatting.clock(live.status.duration)).monospacedDigit()
                        }
                    } else if let progress {
                        HStack(spacing: 6) {
                            ProgressView(value: progress).controlSize(.mini).frame(width: 60)
                            Text("Wordt afgerond", bundle: .module)
                        }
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
}
