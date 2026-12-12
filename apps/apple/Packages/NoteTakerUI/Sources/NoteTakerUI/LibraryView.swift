import SttKit
import SwiftUI
import UniformTypeIdentifiers

/// Recordings in the sidebar, the selected one on the right (mockup 1).
struct LibraryView: View {
    @Bindable var model: AppModel
    @State private var search = ""
    @State private var importing = false
    @State private var confirmDelete: Recording?
    @State private var dropTargeted = false

    static let importTypes: [UTType] = [.audio, .movie]

    private var visible: [Recording] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.recordings }
        return model.recordings.filter { $0.title.localizedStandardContains(q) }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section {
                    ForEach(visible) { r in
                        RecordingRow(recording: r, progress: model.importProgress[r.id], queued: model.queue.contains(r.id))
                            .tag(r.id)
                            .contextMenu {
                                Button(role: .destructive) { confirmDelete = r } label: {
                                    Text("Verwijderen…", bundle: .module)
                                }
                            }
                    }
                } header: {
                    Text("Opnames", bundle: .module)
                }
            }
            .searchable(text: $search, placement: .sidebar, prompt: Text("Zoeken", bundle: .module))
            .navigationSplitViewColumnWidth(min: 210, ideal: 250)
            .onDeleteCommand { if let id = model.selection { confirmDelete = model.recording(id) } }
        } detail: {
            if let id = model.selection, let recording = model.recording(id) {
                RecordingDetailView(model: model, recording: recording)
                    .id(recording.id)
            } else if model.recordings.isEmpty {
                ContentUnavailableView {
                    Label { Text("Nog geen opnames", bundle: .module) } icon: { Image(systemName: "waveform") }
                } description: {
                    Text("Sleep een geluidsbestand hierheen, of kies Importeren.", bundle: .module)
                } actions: {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(recording.title).lineLimit(1)
            Group {
                switch recording.state {
                case .importing:
                    if let progress {
                        HStack(spacing: 6) {
                            ProgressView(value: progress).controlSize(.mini).frame(width: 60)
                            Text("Wordt uitgeschreven", bundle: .module)
                        }
                    } else {
                        Text(queued ? "Wacht op de beurt" : "Wordt uitgeschreven", bundle: .module)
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
