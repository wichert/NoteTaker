import Foundation
import Observation
import SttKit

/// Where the speech models come from. `.real` downloads and loads Parakeet and Silero; `.fake` uses
/// placeholder engines (tests, previews).
public struct ModelProvider: Sendable {
    public var isDownloaded: @Sendable () -> Bool
    public var load: @Sendable (@escaping @Sendable (SpeechModels.Progress) -> Void) async throws -> Engines

    public static func real(_ models: SpeechModels) -> ModelProvider {
        ModelProvider(isDownloaded: { models.isDownloaded }, load: { try await models.load(progress: $0) })
    }

    public static let fake = ModelProvider(isDownloaded: { true }, load: { _ in .fake })
}

/// The library: recordings, their imports, and the one-time model setup.
@MainActor @Observable
public final class AppModel {
    public enum Setup: Equatable {
        /// The models are not on this Mac yet: show the setup screen.
        case needed
        case downloading(SpeechModels.Progress, startedAt: Date)
        case failed(String)
        /// Downloaded. The engines may still be loading; imports wait for them.
        case ready
    }

    public private(set) var setup: Setup = .needed
    public private(set) var recordings: [Recording] = []
    /// Progress of the recording being imported, 0...1.
    public private(set) var importProgress: [UUID: Double] = [:]
    /// Segments finished so far, for the recording being imported.
    public private(set) var liveSegments: [UUID: [Segment]] = [:]
    /// Recordings waiting for their turn (the first one is being imported).
    public private(set) var queue: [UUID] = []
    /// The recording shown in the window. New imports are selected.
    public var selection: UUID?

    public let store: RecordingStore
    private let models: ModelProvider
    private var engines: Engines?
    private var engineLoad: Task<Engines, Error>?
    private var worker: Task<Void, Never>?
    private var current: (id: UUID, task: Task<Void, Never>)?
    private var transcripts: [UUID: Transcript] = [:]

    public init(store: RecordingStore, models: ModelProvider) {
        self.store = store
        self.models = models
    }

    /// The app's own folders and the real models.
    public static func live() -> AppModel {
        AppModel(store: RecordingStore(), models: .real(SpeechModels()))
    }

    // MARK: Setup

    public func start() async {
        recordings = await store.all()
        if models.isDownloaded() {
            setup = .ready
            loadEngines(progress: { _ in })
        } else {
            setup = .needed
        }
        for r in recordings where r.state == .importing { enqueue(r.id) }
    }

    public func downloadModels() {
        if case .downloading = setup { return }
        let started = Date.now
        setup = .downloading(.init(fraction: 0, stage: .downloading), startedAt: started)
        loadEngines { [weak self] p in
            Task { @MainActor in
                guard let self, case .downloading = self.setup else { return }
                self.setup = .downloading(p, startedAt: started)
            }
        }
        Task {
            do {
                _ = try await engineLoad?.value
                setup = .ready
            } catch {
                setup = .failed(Self.describe(error))
            }
        }
    }

    private func loadEngines(progress: @escaping @Sendable (SpeechModels.Progress) -> Void) {
        guard engineLoad == nil else { return }
        let models = models
        let task = Task { try await models.load(progress) }
        engineLoad = task
        Task {
            do {
                engines = try await task.value
            } catch {
                engineLoad = nil // a later attempt can retry
            }
        }
    }

    private func readyEngines() async throws -> Engines {
        if let engines { return engines }
        if engineLoad == nil { loadEngines(progress: { _ in }) }
        guard let engineLoad else { throw CancellationError() }
        return try await engineLoad.value
    }

    // MARK: Library

    /// Adds the files to the library and transcribes them one after another.
    /// Returns the new recordings' ids.
    @discardableResult
    public func importFiles(_ urls: [URL]) async -> [UUID] {
        var added: [UUID] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let recording = try? await store.add(copying: url) else { continue }
            recordings.insert(recording, at: 0)
            added.append(recording.id)
            enqueue(recording.id)
        }
        recordings.sort { $0.createdAt > $1.createdAt }
        if let first = added.first { selection = first }
        return added
    }

    public func recording(_ id: UUID) -> Recording? { recordings.first { $0.id == id } }

    public func rename(_ id: UUID, to title: String) async {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, var r = recording(id), r.title != title else { return }
        r.title = title
        replace(r)
        try? await store.save(r)
    }

    /// Moves the recording to the Trash (stopping its import first).
    public func delete(_ id: UUID) async {
        queue.removeAll { $0 == id }
        if selection == id { selection = nil }
        if current?.id == id { current?.task.cancel() }
        recordings.removeAll { $0.id == id }
        transcripts[id] = nil
        liveSegments[id] = nil
        importProgress[id] = nil
        try? await store.delete(id)
    }

    public func retry(_ id: UUID) async {
        guard var r = recording(id), r.state == .failed else { return }
        r.state = .importing
        r.failure = nil
        replace(r)
        try? await store.save(r)
        enqueue(id)
    }

    /// The stored transcript of a finished recording.
    public func transcript(for id: UUID) async -> Transcript? {
        if let t = transcripts[id] { return t }
        guard let t = try? await store.transcript(for: id) else { return nil }
        transcripts[id] = t
        return t
    }

    public func audioURL(for recording: Recording) -> URL { store.audioURL(for: recording) }

    // MARK: Import queue

    private func enqueue(_ id: UUID) {
        guard !queue.contains(id) else { return }
        queue.append(id)
        if worker == nil {
            worker = Task { await drain() }
        }
    }

    private func drain() async {
        while let id = queue.first {
            if let recording = recording(id) {
                let task = Task { await runImport(recording) }
                current = (id, task)
                await task.value
                current = nil
            }
            queue.removeAll { $0 == id }
        }
        worker = nil
    }

    private func runImport(_ recording: Recording) async {
        let id = recording.id
        do {
            let engines = try await readyEngines()
            importProgress[id] = 0
            liveSegments[id] = []
            for try await event in RecordingImport.run(recording, store: store, engines: engines) {
                switch event {
                case .progress(let p): importProgress[id] = p
                case .transcript(.finalized(let segment)): liveSegments[id, default: []].append(segment)
                case .transcript: break
                case .finished(let r): replace(r)
                }
            }
        } catch is CancellationError {
            // Deleted, or the app is quitting: it stays "importing" and resumes next launch.
        } catch {
            if let stored = await store.all().first(where: { $0.id == id }) { replace(stored) }
        }
        importProgress[id] = nil
        liveSegments[id] = nil
    }

    private func replace(_ r: Recording) {
        if let i = recordings.firstIndex(where: { $0.id == r.id }) { recordings[i] = r }
    }

    static func describe(_ error: Error) -> String {
        if let url = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(url.code) {
            return String(localized: "Geen internetverbinding. Probeer het opnieuw zodra je online bent.", bundle: .module)
        }
        return String(localized: "Het downloaden is niet gelukt. Probeer het opnieuw.", bundle: .module)
    }
}
