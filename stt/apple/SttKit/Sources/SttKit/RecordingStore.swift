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
    /// For a recording made in the app: where its sound comes from. Missing means the microphone
    /// (and for imports, nothing).
    public var source: Source? = nil
    /// The context it belongs to (ADR 0010). Nil, or an id that is not a context (any more):
    /// the first context (``RecordingStore/context(of:in:)``).
    public var contextId: UUID? = nil
    /// The language spoken, taken from its context when it started. Nil means Dutch: only
    /// English is stored.
    public var language: SpokenLanguage? = nil
    /// Its own word list: words for this recording only, typed in or found in its documents.
    public var words: [WordListTerm]? = nil
    /// The merged words (its own and its context's) the transcript is up to date with. Kept, so
    /// an interrupted recording or import goes on with the same words. Older files' `wordList`
    /// reads as this.
    public var applied: [WordListTerm]? = nil
    /// Words added while it was recorded or imported, with the first segment they were used
    /// for: the segments before it are searched for them afterwards.
    public var midway: [MidwayTerm]? = nil
    /// Words of its own list, or from fixes, that occur in its transcript (ADR 0010 section 5).
    public var spoken: [WordListTerm]? = nil
    /// The person's choice for this recording (ADR 0012): true syncs it, false keeps it on this
    /// device only, nil follows its context.
    public var sync: Bool? = nil
    /// The device it was recorded or imported on; nil for recordings from before this was kept.
    public var device: RecordingDevice? = nil
    /// When it really recorded, without the pauses; nil for imports and older recordings.
    public var recorded: [RecordedStretch]? = nil
    /// When a person last changed it (``edited(now:)``); what the app does by itself doesn't count.
    public var editedAt: Date? = nil
    /// The language model has looked for suggestions in it, on one of the person's devices.
    public var suggested: Bool? = nil
    /// `recording.json` could not be read: this stands in for it, so the recording stays in the
    /// library (to delete it, or to look at its folder). Never saved.
    public var isDamaged: Bool? = nil

    /// The language spoken: ``language``, Dutch when it is not set.
    public var spokenLanguage: SpokenLanguage { language ?? .nl }

    /// A person changed it now.
    public mutating func edited(now: Date = .now) { editedAt = Date.edit(now, after: editedAt) }
}

/// A word added during a recording or import, and the first segment it was used for.
public struct MidwayTerm: Codable, Sendable, Hashable {
    public var text: String
    public var alternatives: [String]
    public var fromSegment: UInt64

    public init(text: String, alternatives: [String] = [], fromSegment: UInt64) {
        self.text = text
        self.alternatives = alternatives
        self.fromSegment = fromSegment
    }
}

extension Recording {
    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, importedAt, duration, audioFileName, originalFileName, state, failure
        case wordCount, source, isDamaged, contextId, language, words, applied, midway, spoken
        case sync, device, recorded, editedAt, suggested
        /// Older files' word list (read only): now ``applied``.
        case wordList
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        importedAt = try c.decode(Date.self, forKey: .importedAt)
        duration = try c.decode(Double.self, forKey: .duration)
        audioFileName = try c.decode(String.self, forKey: .audioFileName)
        originalFileName = try c.decode(String.self, forKey: .originalFileName)
        state = try c.decode(State.self, forKey: .state)
        failure = try c.decodeIfPresent(String.self, forKey: .failure)
        wordCount = try c.decode(Int.self, forKey: .wordCount)
        source = try c.decodeIfPresent(Source.self, forKey: .source)
        isDamaged = try c.decodeIfPresent(Bool.self, forKey: .isDamaged)
        contextId = try c.decodeIfPresent(UUID.self, forKey: .contextId)
        language = try c.decodeIfPresent(SpokenLanguage.self, forKey: .language)
        words = try c.decodeIfPresent([WordListTerm].self, forKey: .words)
        applied = try c.decodeIfPresent([WordListTerm].self, forKey: .applied)
            ?? c.decodeIfPresent([WordListTerm].self, forKey: .wordList)
        midway = try c.decodeIfPresent([MidwayTerm].self, forKey: .midway)
        spoken = try c.decodeIfPresent([WordListTerm].self, forKey: .spoken)
        sync = try c.decodeIfPresent(Bool.self, forKey: .sync)
        device = try c.decodeIfPresent(RecordingDevice.self, forKey: .device)
        recorded = try c.decodeIfPresent([RecordedStretch].self, forKey: .recorded)
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
        suggested = try c.decodeIfPresent(Bool.self, forKey: .suggested)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(importedAt, forKey: .importedAt)
        try c.encode(duration, forKey: .duration)
        try c.encode(audioFileName, forKey: .audioFileName)
        try c.encode(originalFileName, forKey: .originalFileName)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(failure, forKey: .failure)
        try c.encode(wordCount, forKey: .wordCount)
        try c.encodeIfPresent(source, forKey: .source)
        try c.encodeIfPresent(isDamaged, forKey: .isDamaged)
        try c.encodeIfPresent(contextId, forKey: .contextId)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(words, forKey: .words)
        try c.encodeIfPresent(applied, forKey: .applied)
        try c.encodeIfPresent(midway, forKey: .midway)
        try c.encodeIfPresent(spoken, forKey: .spoken)
        try c.encodeIfPresent(sync, forKey: .sync)
        try c.encodeIfPresent(device, forKey: .device)
        try c.encodeIfPresent(recorded, forKey: .recorded)
        try c.encodeIfPresent(editedAt, forKey: .editedAt)
        try c.encodeIfPresent(suggested, forKey: .suggested)
    }
}

extension Recording {
    /// Takes over what only the person or the app's screens change, never a recording session or
    /// an import, from a newer copy.
    public mutating func keepPersonsChoices(of newer: Recording) {
        title = newer.title
        contextId = newer.contextId
        words = newer.words
        sync = newer.sync
        recorded = newer.recorded
        editedAt = newer.editedAt
    }
}

extension Date {
    /// The time of an edit at `now`: whole seconds, as the files keep them, and always later than
    /// the edit before it, so two edits in one second still differ.
    static func edit(_ now: Date, after last: Date?) -> Date {
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        guard let last, last >= now else { return now }
        return last.addingTimeInterval(1)
    }
}

/// One folder per recording under `<base>/Recordings/<id>/`:
/// `recording.json`, `audio.<ext>` (the imported file, or `audio.m4a` for a recording made here),
/// `audio-16k.f32` (what the engines read), `transcript.json` (the core's transcript document)
/// and, while recording, `journal.jsonl` (final segments and checkpoints, for crash recovery).
public actor RecordingStore {
    public nonisolated let root: URL
    let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// `syncName`: the folder with what sync remembers (``CloudTransport/folderName``).
    public init(baseDirectory: URL = SpeechModels.defaultBaseDirectory, syncName: String = "Sync") {
        root = baseDirectory.appendingPathComponent("Recordings", isDirectory: true)
        self.syncName = syncName
    }

    private nonisolated let syncName: String

    /// What sync keeps, `<base>/Sync` (ADR 0012).
    nonisolated var syncFolder: SyncFolder {
        SyncFolder(root.deletingLastPathComponent().appendingPathComponent(syncName, isDirectory: true))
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
            originalFileName: "", state: .failed, failure: nil, wordCount: 0, isDamaged: true)
    }

    /// Copies `file` into a new recording folder. The caller holds any security-scoped access.
    /// - Parameters:
    ///   - context: the context it goes into.
    ///   - language: its context's language (stored only when it is English).
    ///   - words: its own word list.
    ///   - applied: the merged words it is transcribed with.
    ///   - device: the device it is made on.
    public func add(
        copying file: URL, context: UUID? = nil, language: SpokenLanguage = .nl, words: [WordListTerm] = [],
        applied: [WordListTerm] = [], device: RecordingDevice? = nil, now: Date = .now
    ) throws -> Recording {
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
        var recording = Recording(
            id: id, title: file.deletingPathExtension().lastPathComponent, createdAt: min(created, now),
            importedAt: now, duration: 0, audioFileName: audioName, originalFileName: file.lastPathComponent,
            state: .importing, failure: nil, wordCount: 0)
        recording.device = device
        Self.give(&recording, context: context, language: language, words: words, applied: applied)
        try write(recording)
        return recording
    }

    /// A new, empty recording to record into. The parameters are those of
    /// ``add(copying:context:language:words:applied:device:now:)``.
    public func addRecording(
        title: String, context: UUID? = nil, language: SpokenLanguage = .nl, words: [WordListTerm] = [],
        applied: [WordListTerm] = [], source: Recording.Source = .microphone, device: RecordingDevice? = nil,
        now: Date = .now
    ) throws -> Recording {
        let id = UUID()
        try FileManager.default.createDirectory(at: folder(for: id), withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        var recording = Recording(
            id: id, title: title, createdAt: now, importedAt: now, duration: 0, audioFileName: "audio.m4a",
            originalFileName: "", state: .recording, failure: nil, wordCount: 0,
            source: source == .microphone ? nil : source)
        recording.device = device
        Self.give(&recording, context: context, language: language, words: words, applied: applied)
        try write(recording)
        return recording
    }

    /// The fields a new recording starts with; empty ones (and Dutch) are left out of the file.
    private static func give(
        _ recording: inout Recording, context: UUID?, language: SpokenLanguage, words: [WordListTerm],
        applied: [WordListTerm]
    ) {
        recording.contextId = context
        recording.language = language == .nl ? nil : language
        recording.words = words.isEmpty ? nil : words
        recording.applied = applied.isEmpty ? nil : applied
    }

    nonisolated var wordListsURL: URL {
        root.deletingLastPathComponent().appendingPathComponent("word-lists.json")
    }

    /// The word lists of `word-lists.json` (before ADR 0010), in their order, for the migration to
    /// contexts (``contexts(defaultName:)``). A file that cannot be decoded is kept aside as
    /// `word-lists.damaged.json` (the next save would replace it) and no lists are returned.
    public func wordLists() -> [WordList] {
        readWordLists() ?? []
    }

    /// Like ``wordLists()``, but nil when `word-lists.json` exists and cannot be read (it is left
    /// where it is); no file is no lists.
    func readWordLists() -> [WordList]? {
        guard FileManager.default.fileExists(atPath: wordListsURL.path) else { return [] }
        guard let data = try? Data(contentsOf: wordListsURL) else { return nil }
        if let lists = try? decoder.decode([WordList].self, from: data) { return lists }
        try? keepAside(wordListsURL, as: "word-lists.damaged")
        return []
    }

    /// Moves a file that cannot be read to `<name>.json` beside it, or `<name>-2.json`, … when
    /// that is taken: an earlier damaged copy may be the only one of a person's words.
    nonisolated func keepAside(_ url: URL, as name: String) throws {
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        var aside = folder.appendingPathComponent("\(name).json")
        var n = 2
        while fm.fileExists(atPath: aside.path) {
            aside = folder.appendingPathComponent("\(name)-\(n).json")
            n += 1
        }
        try fm.moveItem(at: url, to: aside)
    }

    /// Writes `word-lists.json` (only the migration's tests do: the app keeps contexts).
    func saveWordLists(_ lists: [WordList]) throws {
        try FileManager.default.createDirectory(
            at: wordListsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(lists).write(to: wordListsURL, options: .atomic)
    }

    /// Writes `recording.json`. What is the person's (``Recording/keepPersonsChoices(of:)``) is
    /// changed with ``rename(_:to:)`` and ``update(_:_:)``: a save from an import or a recording,
    /// which started with an older copy, keeps what a person changed meanwhile. Returns what was
    /// written.
    @discardableResult
    public func save(_ recording: Recording) throws -> Recording {
        guard recording.isDamaged != true else { return recording }
        var recording = recording
        if let stored = stored(recording.id) {
            recording.keepPersonsChoices(of: stored)
        }
        try write(recording)
        return recording
    }

    /// Changes a recording's `recording.json` as it is on disk (read, change, write). Returns
    /// what was written, or nil for a recording whose `recording.json` is missing or cannot be
    /// read (it is not overwritten).
    @discardableResult
    public func update(_ id: UUID, _ change: @Sendable (inout Recording) -> Void) throws -> Recording? {
        guard var recording = stored(id) else { return nil }
        change(&recording)
        try write(recording)
        return recording
    }

    /// Gives a recording another title, and changes nothing else on disk. Returns nil for a
    /// recording whose `recording.json` is missing or cannot be read (it is not overwritten).
    @discardableResult
    public func rename(_ id: UUID, to title: String) throws -> Recording? {
        try update(id) { $0.title = title }
    }

    func stored(_ id: UUID) -> Recording? {
        guard let data = try? Data(contentsOf: metadataURL(for: id)) else { return nil }
        return try? decoder.decode(Recording.self, from: data)
    }

    func write(_ recording: Recording) throws {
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

    /// Moves the recording's folder to the Trash, so it can still be recovered. `elsewhere`: it
    /// was deleted on another device, so the others know. Else that is noted first, for the next
    /// sync (ADR 0012): a missing folder alone never counts as deleted. `isPrivate`: it was kept
    /// on this device, so the others keep theirs.
    public func delete(_ id: UUID, elsewhere: Bool = false, isPrivate: Bool = false) throws {
        let folder = folder(for: id)
        if !elsewhere { try syncFolder.noteDeleted(SyncRecordID(.recording, id), isPrivate: isPrivate) }
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        #if os(macOS)
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        #else
        try FileManager.default.removeItem(at: folder)
        #endif
    }
}
