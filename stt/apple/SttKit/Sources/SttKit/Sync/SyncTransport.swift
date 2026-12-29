import Foundation

/// What is kept in the person's iCloud (ADR 0012 section 2), and how ``LibrarySync`` reaches it.
/// `FakeCloud` is the one for tests.
public struct SyncRecordID: Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case recording, context, key, sound
    }

    public var kind: Kind
    public var name: String

    public init(kind: Kind, name: String) {
        self.kind = kind
        self.name = name
    }

    init(_ kind: Kind, _ id: UUID) { self.init(kind: kind, name: id.uuidString) }

    /// The key all the person's devices share. One name, so there is never a second one. It is the
    /// first thing saved, and makes the zones: another key means that all data was deleted.
    static let key = SyncRecordID(kind: .key, name: "recorder-key")

    public var zone: SyncZone { kind == .sound ? .sound : .library }
    var uuid: UUID? { UUID(uuidString: name) }
}

/// Fetched one after the other: the text comes before the sound.
public enum SyncZone: String, Codable, Sendable, CaseIterable {
    case library = "Library"
    case sound = "Sound"
}

/// Which version of a record this is. A save names the version it replaces, and is refused when
/// iCloud has another.
public struct SyncTag: Hashable, Codable, Sendable {
    public var version: String
    /// What the transport needs to save over this version (CloudKit: the record's system fields).
    public var data: Data

    public init(version: String, data: Data = Data()) {
        self.version = version
        self.data = data
    }
}

public struct SyncRecord: Sendable {
    /// What this app writes. A record with a higher number is left alone: a newer app made it.
    public static let schema = 1

    public var id: SyncRecordID
    public var schema: Int
    /// A person deleted it: the record stays, emptied, so the other devices delete theirs too.
    public var isDeleted: Bool
    /// JSON, or the key's bytes. Private: the transport encrypts it.
    public var content: Data
    /// The transcript or the sound. One that was received is only there until `take` returns.
    public var file: URL?
    /// The version this is, or for a save, the one it replaces; nil when there is none yet.
    public var tag: SyncTag?

    public init(
        id: SyncRecordID, schema: Int = SyncRecord.schema, isDeleted: Bool = false, content: Data = Data(),
        file: URL? = nil, tag: SyncTag? = nil
    ) {
        self.id = id
        self.schema = schema
        self.isDeleted = isDeleted
        self.content = content
        self.file = file
        self.tag = tag
    }
}

/// Some of the changes in a zone. `cursor` goes with the next question, once these are on disk.
public struct SyncChanges: Sendable {
    public var changed: [SyncRecord]
    /// Records that are really gone: sync was turned off for them.
    public var removed: [SyncRecordID]
    public var cursor: Data

    public init(changed: [SyncRecord], removed: [SyncRecordID], cursor: Data) {
        self.changed = changed
        self.removed = removed
        self.cursor = cursor
    }
}

public enum SyncError: Error, Equatable {
    case signedOut
    case offline
    /// The person's iCloud is full.
    case full
    /// iCloud has another version than the one a save would replace.
    case changed
    /// A save would replace a record that isn't there any more.
    case gone
    /// The zone isn't there: never made, or the person deleted the app's data in iCloud.
    case zoneGone
    /// The cursor is too old, or from before all data was deleted: ask for everything again.
    case cursorExpired
    /// iCloud asks to wait.
    case busy(retryAfter: TimeInterval)
    case failed(String)
}

public protocol SyncTransport: Sendable {
    /// Which iCloud account this is, for telling another one apart. Throws ``SyncError/signedOut``.
    func account() async throws -> String

    /// Hands over what changed in a zone since `cursor` (nil: everything there is), in one or more
    /// parts. When `take` throws, it stops there and throws that. A sound comes without its file:
    /// that is only fetched by asking for the record.
    func changes(
        in zone: SyncZone, since cursor: Data?, _ take: @Sendable (SyncChanges) async throws -> Void
    ) async throws

    /// One record as it is now, or nil. Its file is the caller's to move or remove.
    func record(_ id: SyncRecordID) async throws -> SyncRecord?

    /// Saves a record over the version its tag names, and returns the new version. Throws
    /// ``SyncError/changed`` or ``SyncError/gone`` when that isn't possible. Only a new
    /// ``SyncRecordID/key`` makes the zones; without them, anything else throws
    /// ``SyncError/zoneGone``, so nothing is sent after a person deleted the app's data.
    func save(_ record: SyncRecord) async throws -> SyncTag

    /// Really removes a record; one that isn't there is fine.
    func remove(_ id: SyncRecordID) async throws
}
