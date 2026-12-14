import Foundation

/// A recording in the library. Stored as `recording.json` in the recording's folder.
public struct Recording: Codable, Identifiable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        /// Being recorded. Found in this state at launch, the recording was interrupted (the app
        /// quit or crashed): it can be continued or finished from its journal.
        case recording
        /// Being decoded and transcribed. A recording left in this state (the app quit) is resumed.
        case importing
        case ready
        case failed
    }

    /// Where a recording made in the app gets its sound.
    public enum Source: String, Codable, Sendable {
        /// The microphone only.
        case microphone
        /// An online meeting on this Mac: the microphone and the sound the Mac plays, mixed.
        case meeting
    }

    public let id: UUID
    public var title: String
    /// When the audio was made (the file's creation date), or imported.
    public var createdAt: Date
    public var importedAt: Date
    /// Seconds; 0 until known.
    public var duration: Double
    /// The imported file, kept as is for playback and export; for a recording made in the app,
    /// `audio.m4a`, written when the recording ends.
    public var audioFileName: String
    /// Empty for a recording made in the app.
    public var originalFileName: String
    public var state: State
    /// Why the import failed, for the user.
    public var failure: String?
    public var wordCount: Int
    /// The word list it is transcribed with: the lists in use when it was made. Kept, so an
    /// interrupted recording or import goes on with the same words.
    public var wordList: [WordListTerm]?
    /// For a recording made in the app: where its sound comes from. Missing means the microphone
    /// (and for imports, nothing).
    public var source: Source? = nil
    /// `recording.json` could not be read: this stands in for it, so the recording stays in the
    /// library (to delete it, or to look at its folder). Never saved.
    public var isDamaged: Bool? = nil
}

/// One folder per recording under `<base>/Recordings/<id>/`:
/// `recording.json`, `audio.<ext>` (the imported file, or `audio.m4a` for a recording made here),
/// `audio-16k.f32` (what the engines read), `transcript.json` (the core's transcript document)
/// and, while recording, `journal.jsonl` (final segments and checkpoints, for crash recovery).
public actor RecordingStore {
    public nonisolated let root: URL
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(baseDirectory: URL = SpeechModels.defaultBaseDirectory) {
        root = baseDirectory.appendingPathComponent("Recordings", isDirectory: true)
    }

    public nonisolated func folder(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    public nonisolated func audioURL(for recording: Recording) -> URL {
        folder(for: recording.id).appendingPathComponent(recording.audioFileName)
    }
    public nonisolated func analysisURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("audio-16k.f32") }
    public nonisolated func journalURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("journal.jsonl") }
    nonisolated func transcriptURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("transcript.json") }
    nonisolated func metadataURL(for id: UUID) -> URL { folder(for: id).appendingPathComponent("recording.json") }

    /// All recordings, newest first.
    ///
    /// A folder whose `recording.json` cannot be read shows as a damaged recording (see
    /// ``Recording/isDamaged``). A folder without one is what an import or a new recording left
    /// when the app stopped before saving it; it is removed when it holds no more than a partial
    /// copy of the imported file, and shown as damaged otherwise.
    public func all() -> [Recording] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return folders.compactMap { folder in
            guard let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
            let metadata = metadataURL(for: id)
            if let data = try? Data(contentsOf: metadata), let recording = try? decoder.decode(Recording.self, from: data) {
                return recording
            }
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            if !FileManager.default.fileExists(atPath: metadata.path), files.allSatisfy({ $0.hasPrefix("audio.") }) {
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            return damaged(id, folder: folder)
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    private func damaged(_ id: UUID, folder: URL) -> Recording {
        let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        let audio = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .first { $0.hasPrefix("audio.") && $0 != "audio-16k.f32" } ?? "audio.m4a"
        return Recording(
            id: id, title: "", createdAt: created, importedAt: created, duration: 0, audioFileName: audio,
            originalFileName: "", state: .failed, failure: nil, wordCount: 0, wordList: nil, isDamaged: true)
    }

    /// Copies `file` into a new recording folder. The caller holds any security-scoped access.
    public func add(copying file: URL, wordList: [WordListTerm] = [], now: Date = .now) throws -> Recording {
        let id = UUID()
        let folder = folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = file.pathExtension.isEmpty ? "audio" : file.pathExtension.lowercased()
        let audioName = "audio.\(ext)"
        do {
            try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(audioName))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        // Whole seconds: recording.json stores ISO 8601 dates.
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
            .map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) } ?? now
        let recording = Recording(
            id: id, title: file.deletingPathExtension().lastPathComponent, createdAt: min(created, now),
            importedAt: now, duration: 0, audioFileName: audioName, originalFileName: file.lastPathComponent,
            state: .importing, failure: nil, wordCount: 0, wordList: wordList.isEmpty ? nil : wordList)
        try write(recording)
        return recording
    }

    /// A new, empty recording to record into.
    public func addRecording(
        title: String, wordList: [WordListTerm] = [], source: Recording.Source = .microphone, now: Date = .now
    ) throws -> Recording {
        let id = UUID()
        try FileManager.default.createDirectory(at: folder(for: id), withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let recording = Recording(
            id: id, title: title, createdAt: now, importedAt: now, duration: 0, audioFileName: "audio.m4a",
            originalFileName: "", state: .recording, failure: nil, wordCount: 0,
            wordList: wordList.isEmpty ? nil : wordList, source: source == .microphone ? nil : source)
        try write(recording)
        return recording
    }

    nonisolated var wordListsURL: URL {
        root.deletingLastPathComponent().appendingPathComponent("word-lists.json")
    }

    /// The user's word lists, in their order. A file that cannot be read is kept aside as
    /// `word-lists.damaged.json` (the next save would replace it) and no lists are returned.
    public func wordLists() -> [WordList] {
        guard let data = try? Data(contentsOf: wordListsURL) else { return [] }
        if let lists = try? decoder.decode([WordList].self, from: data) { return lists }
        let aside = wordListsURL.deletingLastPathComponent().appendingPathComponent("word-lists.damaged.json")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: wordListsURL, to: aside)
        return []
    }

    public func saveWordLists(_ lists: [WordList]) throws {
        try FileManager.default.createDirectory(
            at: wordListsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(lists).write(to: wordListsURL, options: .atomic)
    }

    /// Writes `recording.json`. The title is the person's (``rename(_:to:)``): a save from an
    /// import or a recording, which started with an older copy, keeps the title on disk.
    /// Returns what was written.
    @discardableResult
    public func save(_ recording: Recording) throws -> Recording {
        guard recording.isDamaged != true else { return recording }
        var recording = recording
        if let stored = stored(recording.id) { recording.title = stored.title }
        try write(recording)
        return recording
    }

    /// Gives a recording another title, and changes nothing else on disk. Returns nil for a
    /// recording whose `recording.json` is missing or cannot be read (it is not overwritten).
    @discardableResult
    public func rename(_ id: UUID, to title: String) throws -> Recording? {
        guard var recording = stored(id) else { return nil }
        recording.title = title
        try write(recording)
        return recording
    }

    private func stored(_ id: UUID) -> Recording? {
        guard let data = try? Data(contentsOf: metadataURL(for: id)) else { return nil }
        return try? decoder.decode(Recording.self, from: data)
    }

    private func write(_ recording: Recording) throws {
        try encoder.encode(recording).write(to: metadataURL(for: recording.id), options: .atomic)
    }

    public func saveTranscript(_ transcript: Transcript, for id: UUID) throws {
        try Data(transcriptToJson(transcript: transcript).utf8).write(to: transcriptURL(for: id), options: .atomic)
    }

    /// The stored transcript, or nil when there is none yet.
    public func transcript(for id: UUID) throws -> Transcript? {
        guard let data = try? Data(contentsOf: transcriptURL(for: id)) else { return nil }
        return try transcriptFromJson(json: String(decoding: data, as: UTF8.self))
    }

    /// Moves the recording's folder to the Trash, so it can still be recovered.
    public func delete(_ id: UUID) throws {
        let folder = folder(for: id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        #if os(macOS)
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        #else
        try FileManager.default.removeItem(at: folder)
        #endif
    }
}
