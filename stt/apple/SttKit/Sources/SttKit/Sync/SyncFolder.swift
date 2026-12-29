import CryptoKit
import Foundation

/// The content of a `Recording` or `Context` record, as JSON.
struct SyncContent<Part: Codable & Sendable>: Codable, Sendable {
    var part: Part
    var editedAt: Date?
    /// The device that made this version: it decides between two edits of the same second.
    var editedBy: UUID?
}

/// The version of a recording this device last synced (ADR 0012 section 6).
struct RecordingBase: Codable, Sendable {
    enum Sound: String, Codable, Sendable {
        /// Not in iCloud as far as this device knows.
        case none
        case there
    }

    var part: SharedRecording
    var editedAt: Date?
    /// Its version in iCloud; nil when it isn't there.
    var tag: SyncTag?
    /// It was in iCloud, and another device took it out: nothing is sent until the recording is
    /// kept on this device here too. The base stays, so the versions can still be merged if a
    /// person lets it sync again.
    var isGone = false
    /// It came from another device, so its `audio.m4a` is the compact copy, also of an import.
    var received = false
    var sound = Sound.none
    /// The base transcript's file is named after its content.
    var transcript: String
    /// Digest of the `transcript.json` here that says the same as the base: then it needn't be
    /// read to know that nothing changed.
    var same: String?
    /// The recording's `editedAt` then, when it isn't the base's: an edit that was taken back, or
    /// that said the same as another device's. It isn't one still to be sent.
    var sameAt: Date?

    /// Whether a person edited the recording here since, going by its `editedAt`.
    func isEdited(at edited: Date?) -> Bool { edited != editedAt && edited != sameAt }
}

struct ContextBase: Codable, Sendable {
    var part: SharedContext
    var editedAt: Date?
    var tag: SyncTag?
    var isGone = false
    /// A person deleted it on another device; decided once its recordings are known.
    var isDeleted: Bool?
    /// It came from another device.
    var received: Bool?
}

/// Everything sync has to remember that isn't about one recording: `Sync/state.json`.
struct SyncState: Codable, Sendable {
    var isOn = false
    var stopped: SyncStatus.Stopped?
    var account: String?
    var schema = SyncRecord.schema
    /// The device this was written on: after a restore on another one, everything is fetched anew.
    var device: UUID?
    var cursors: [String: Data] = [:]
    var key: Data?
    /// While everything is fetched anew: known records not seen yet. What is left is gone.
    var unseen: Set<SyncRecordID>?
    /// Records made by a newer app.
    var tooNew: Set<SyncRecordID> = []
    /// Contexts kept on this device that have recordings in iCloud, from another device.
    var skipped: Set<UUID> = []
    /// Recordings whose change couldn't be taken in yet (someone was editing them).
    var waiting: Set<UUID> = []
    /// By id, as a string: JSON has no other keys.
    var contexts: [String: ContextBase] = [:]
}

/// `<library>/Sync/`: the state, a base per recording, and the notes of what a person deleted.
struct SyncFolder: Sendable {
    let url: URL

    init(_ url: URL) { self.url = url }

    private var stateURL: URL { url.appendingPathComponent("state.json") }
    private var recordings: URL { url.appendingPathComponent("Recordings", isDirectory: true) }
    private var deleted: URL { url.appendingPathComponent("Deleted", isDirectory: true) }
    /// For files on their way: emptied at every start.
    var temporary: URL { url.appendingPathComponent("Temporary", isDirectory: true) }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func encode(_ value: some Encodable) throws -> Data { try encoder.encode(value) }
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T { try decoder.decode(type, from: data) }
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    // MARK: State

    /// Nil when sync was never on here. A state that can't be read counts as one that is off: the
    /// person turns it on again, and everything is compared anew.
    func state() -> SyncState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? Self.decode(SyncState.self, from: data)
    }

    func save(_ state: SyncState) throws { try write(Self.encode(state), to: stateURL) }

    // MARK: Bases

    func bases() -> [UUID: RecordingBase] {
        var out: [UUID: RecordingBase] = [:]
        for file in (try? FileManager.default.contentsOfDirectory(at: recordings, includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file),
                  let base = try? Self.decode(RecordingBase.self, from: data) else { continue }
            out[id] = base
        }
        return out
    }

    /// The transcript goes first, in a file of its own: the base that names it is always whole.
    func save(_ base: RecordingBase, transcript: Data?, for id: UUID) throws {
        let folder = transcripts(of: id)
        if let transcript { try write(transcript, to: folder.appendingPathComponent(base.transcript)) }
        try write(Self.encode(base), to: recordings.appendingPathComponent("\(id.uuidString).json"))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name != base.transcript {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    func transcript(of base: RecordingBase, for id: UUID) -> Transcript? {
        guard let data = try? Data(contentsOf: transcripts(of: id).appendingPathComponent(base.transcript)) else { return nil }
        return try? transcriptFromJson(json: String(decoding: data, as: UTF8.self))
    }

    func removeBase(of id: UUID) {
        try? FileManager.default.removeItem(at: recordings.appendingPathComponent("\(id.uuidString).json"))
        try? FileManager.default.removeItem(at: transcripts(of: id))
    }

    func removeAllBases() { try? FileManager.default.removeItem(at: recordings) }

    private func transcripts(of id: UUID) -> URL { recordings.appendingPathComponent(id.uuidString, isDirectory: true) }

    // MARK: Deleted by a person

    /// Before it is deleted. `isPrivate`: a person had it kept on this device, so a copy that may
    /// still be in iCloud goes, but the other devices keep theirs. Nothing to note when sync was
    /// never on.
    func noteDeleted(_ id: SyncRecordID, isPrivate: Bool = false) throws {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
        try write(Data((isPrivate ? "private" : "").utf8), to: note(of: id))
    }

    private func note(of id: SyncRecordID) -> URL { deleted.appendingPathComponent("\(id.kind.rawValue)-\(id.name)") }

    func wasPrivate(_ id: SyncRecordID) -> Bool {
        (try? Data(contentsOf: note(of: id))) == Data("private".utf8)
    }

    func deletions() -> [SyncRecordID] {
        ((try? FileManager.default.contentsOfDirectory(atPath: deleted.path)) ?? []).sorted().compactMap { name in
            guard let dash = name.firstIndex(of: "-"), let kind = SyncRecordID.Kind(rawValue: String(name[..<dash])) else { return nil }
            return SyncRecordID(kind: kind, name: String(name[name.index(after: dash)...]))
        }
    }

    func forgetDeleted(_ id: SyncRecordID) {
        try? FileManager.default.removeItem(at: note(of: id))
    }

    // MARK: Files on their way

    func emptyTemporary() { try? FileManager.default.removeItem(at: temporary) }

    func newTemporary(_ pathExtension: String = "") throws -> URL {
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let url = temporary.appendingPathComponent(UUID().uuidString)
        return pathExtension.isEmpty ? url : url.appendingPathExtension(pathExtension)
    }
}
