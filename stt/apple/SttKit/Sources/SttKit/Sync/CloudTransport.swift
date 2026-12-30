import CloudKit
import Foundation

/// The person's own iCloud: the private database of the app's container (ADR 0012 section 2).
///
/// Plain CloudKit operations, not `CKSyncEngine`: that moves its own cursor on, also when what
/// came in couldn't be saved here, and ``LibrarySync`` has to be the one to say when it may.
public final class CloudTransport: SyncTransport {
    public static let container = "iCloud.biz.simplon.notetaker"

    /// Whether this build is signed for iCloud. The build setting `NOTETAKER_ICLOUD` chooses the
    /// entitlements and this value together: without them, CloudKit ends the app.
    public static var isAvailable: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NoteTakerICloud") as? String == "YES"
    }

    /// The folder in the library with what sync remembers. A build on CloudKit's Development
    /// environment has one of its own: that has other data than Production, so what one
    /// remembers would look deleted to the other.
    public static var folderName: String {
        isAvailable && Bundle.main.object(forInfoDictionaryKey: "NoteTakerICloudEnvironment") as? String != "Production"
            ? "Sync-Development" : "Sync"
    }

    /// Posted when the person signs in or out of iCloud, or changes accounts.
    public static let accountChanged = Notification.Name.CKAccountChanged

    /// Transcripts come with the page they are in, so not too many at once.
    static let pageSize = 50

    private let database: any CloudDatabase
    /// Before the zones' names, for a check that must stay away from the person's own.
    private let prefix: String
    private let account: AccountCheck
    /// The account whose devices iCloud tells of changes.
    private let subscribed = Locked<String?>(nil)
    private let person = Locked<String?>(nil)

    /// Only in a build where ``isAvailable`` holds.
    public convenience init(zonePrefix: String = "") {
        self.init(database: PrivateDatabase(CKContainer(identifier: Self.container)), zonePrefix: zonePrefix)
    }

    init(database: any CloudDatabase, zonePrefix: String = "", notifications: NotificationCenter = .default) {
        self.database = database
        account = AccountCheck(notifications)
        prefix = zonePrefix
    }

    // MARK: Transport

    public func account() async throws -> String {
        let asked = account.current
        let name = try await mapped { try await self.database.account() }
        guard let name else { throw SyncError.signedOut }
        account.passed(asked)
        person.value = name
        return name
    }

    public func changes(
        in zone: SyncZone, since cursor: Data?, _ take: @Sendable (SyncChanges) async throws -> Void
    ) async throws {
        var cursor = cursor, more = true
        while more {
            try account.check()
            let since = cursor
            let page = try await mapped {
                try await self.database.changes(
                    in: self.id(of: zone), since: since,
                    // Sounds without the sound itself: this device may have sent it.
                    keys: zone == .sound ? [CloudRecord.Key.schema, CloudRecord.Key.deleted] : nil,
                    limit: Self.pageSize)
            }
            try account.check()
            let changed = try page.changed.compactMap(CloudRecord.decode)
            defer { for record in changed { remove(record.file) } }
            try await take(SyncChanges(
                changed: changed,
                removed: page.removed.compactMap { id, type in
                    CloudRecord.kind(of: type).map { SyncRecordID(kind: $0, name: id.recordName) }
                },
                cursor: page.cursor))
            cursor = page.cursor
            more = page.more
        }
        // A bonus: it's asked for again in a next round when it fails.
        if subscribed.value != person.value {
            do {
                try await database.subscribe()
                subscribed.value = person.value
            } catch {}
        }
    }

    public func record(_ id: SyncRecordID) async throws -> SyncRecord? {
        try account.check()
        do {
            let found = try await mapped { try await self.database.record(self.id(of: id)) }
            try account.check()
            return try CloudRecord.decode(found)
        } catch SyncError.gone, SyncError.zoneGone {
            return nil
        }
    }

    public func save(_ record: SyncRecord) async throws -> SyncTag {
        try account.check()
        let id = id(of: record.id)
        do {
            return try await CloudRecord.tag(of: database.save(CloudRecord.encode(record, id: id)))
        } catch let error where record.id == .key && record.tag == nil && SyncError(cloud: error) == .zoneGone {
            // Never made, or the person had the data deleted and turned sync on again. After a
            // reset of the encrypted data the old zones are still there, and of no use.
            if (error as NSError).userInfo[CKErrorUserDidResetEncryptedDataKey] as? Bool == true { try await removeZones() }
            for zone in Self.zones {
                try account.check()
                try await mapped { try await self.database.makeZone(self.id(of: zone)) }
            }
            try account.check()
            return try await mapped {
                try await CloudRecord.tag(of: self.database.save(CloudRecord.encode(record, id: id)))
            }
        } catch {
            throw SyncError.mapped(error)
        }
    }

    public func remove(_ id: SyncRecordID) async throws {
        try account.check()
        do {
            try await mapped { try await self.database.remove(self.id(of: id)) }
        } catch SyncError.gone, SyncError.zoneGone {
            // Gone already.
        }
    }

    /// Removes the zones with a `zonePrefix`, with everything in them: for the check.
    public func removeTestZones() async throws {
        precondition(!prefix.isEmpty)
        try await removeZones()
    }

    /// The library's is made last, and removed last: where it is, the other is too, and after a
    /// reset its error keeps telling so until both are renewed.
    private static let zones = [SyncZone.sound, .library]

    private func removeZones() async throws {
        for zone in Self.zones {
            try account.check()
            do {
                try await mapped { try await self.database.removeZone(self.id(of: zone)) }
            } catch SyncError.zoneGone {}
        }
    }

    // MARK: Names

    private func id(of zone: SyncZone) -> CKRecordZone.ID { CKRecordZone.ID(zoneName: prefix + zone.rawValue) }
    private func id(of id: SyncRecordID) -> CKRecord.ID { CKRecord.ID(recordName: id.name, zoneID: self.id(of: id.zone)) }

    private func remove(_ file: URL?) {
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func mapped<Result: Sendable>(_ body: @Sendable () async throws -> Result) async throws -> Result {
        do { return try await body() } catch { throw SyncError.mapped(error) }
    }
}

/// Nothing goes to, or comes from, an account that wasn't looked at since the last time it
/// changed: ``LibrarySync`` asks for it only at the start of a round.
private final class AccountCheck: NSObject, @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var changes = 0
    private var checked: Int?

    init(_ center: NotificationCenter) {
        self.center = center
        super.init()
        center.addObserver(self, selector: #selector(changed), name: .CKAccountChanged, object: nil)
    }

    deinit { center.removeObserver(self) }

    @objc private func changed() { lock.withLock { changes += 1 } }

    var current: Int { lock.withLock { changes } }
    func passed(_ asked: Int) { lock.withLock { checked = asked } }

    func check() throws {
        guard lock.withLock({ checked == changes }) else { throw SyncError.busy(retryAfter: 2) }
    }
}

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: Records

/// A ``SyncRecord`` as CloudKit keeps it. The types and fields are the container's schema: once
/// in Production, none can be removed, or be encrypted later.
enum CloudRecord {
    enum Key {
        static let schema = "schema"
        static let deleted = "deleted"
        /// Encrypted. What it holds, `editedAt` too, is JSON of ``SyncContent``.
        static let content = "content"
        /// An asset; those are always encrypted.
        static let file = "file"
    }

    static func type(of kind: SyncRecordID.Kind) -> CKRecord.RecordType {
        switch kind {
        case .recording: "Recording"
        case .context: "Context"
        case .key: "Key"
        case .sound: "Audio"
        }
    }

    /// Nil: a newer app's.
    static func kind(of type: CKRecord.RecordType) -> SyncRecordID.Kind? {
        [.recording, .context, .key, .sound].first { self.type(of: $0) == type }
    }

    static func encode(_ record: SyncRecord, id: CKRecord.ID) throws -> CKRecord {
        let new: CKRecord
        if let tag = record.tag {
            // The version it replaces is in these fields: iCloud compares it with what it has.
            let coder = try NSKeyedUnarchiver(forReadingFrom: tag.data)
            defer { coder.finishDecoding() }
            guard let known = CKRecord(coder: coder), known.recordID == id else { throw SyncError.failed("bad tag") }
            new = known
        } else {
            new = CKRecord(recordType: type(of: record.id.kind), recordID: id)
        }
        new[Key.schema] = record.schema
        new[Key.deleted] = record.isDeleted ? 1 : 0
        // Smaller, since a record without its files can't be over 1 MB: a word list may be long.
        new.encryptedValues[Key.content] = record.content.isEmpty
            ? Data() : try (record.content as NSData).compressed(using: .zlib) as Data
        new[Key.file] = record.file.map(CKAsset.init(fileURL:))
        return new
    }

    /// With its file as a copy, which is the caller's: CloudKit may remove its own at any time.
    static func decode(_ record: CKRecord) throws -> SyncRecord? {
        guard let kind = kind(of: record.recordType) else { return nil }
        guard let schema = record[Key.schema] as? Int else { throw SyncError.failed("no schema") }
        let packed = record.encryptedValues[Key.content] as? Data ?? Data()
        var new = try SyncRecord(
            id: SyncRecordID(kind: kind, name: record.recordID.recordName), schema: schema,
            isDeleted: record[Key.deleted] as? Int == 1,
            // A newer app may write it in another way: that is left alone anyway.
            content: packed.isEmpty || schema > SyncRecord.schema
                ? packed : (packed as NSData).decompressed(using: .zlib) as Data,
            tag: tag(of: record))
        if let file = (record[Key.file] as? CKAsset)?.fileURL {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: file, to: copy)
            new.file = copy
        }
        return new
    }

    static func tag(of record: CKRecord) throws -> SyncTag {
        guard let version = record.recordChangeTag else { throw SyncError.failed("no version") }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return SyncTag(version: version, data: coder.encodedData)
    }
}

extension SyncError {
    /// CloudKit's error as one of these; anything else as it is.
    static func mapped(_ error: any Error) -> any Error {
        if error is SyncError || error is CancellationError { return error }
        if (error as? CKError)?.code == .operationCancelled { return CancellationError() }
        return SyncError(cloud: error) ?? .failed("\(error)")
    }

    init?(cloud error: any Error) {
        guard let error = error as? CKError else { return nil }
        if error.code == .partialFailure, let one = error.partialErrorsByItemID?.values.first(where: {
            ($0 as? CKError)?.code != .batchRequestFailed
        }) {
            self.init(cloud: one)
            return
        }
        switch error.code {
        case .notAuthenticated, .accountTemporarilyUnavailable: self = .signedOut
        case .networkUnavailable, .networkFailure, .serverResponseLost: self = .offline
        case .quotaExceeded: self = .full
        case .serverRecordChanged: self = .changed
        case .unknownItem: self = .gone
        case .zoneNotFound, .userDeletedZone: self = .zoneGone
        case .changeTokenExpired: self = .cursorExpired
        case .requestRateLimited, .serviceUnavailable, .zoneBusy: self = .busy(retryAfter: error.retryAfterSeconds ?? 30)
        default:
            guard let wait = error.retryAfterSeconds else { return nil }
            self = .busy(retryAfter: wait)
        }
    }
}

// MARK: CloudKit

struct CloudPage: Sendable {
    var changed: [CKRecord]
    var removed: [(CKRecord.ID, CKRecord.RecordType)]
    var cursor: Data
    var more: Bool
}

/// What ``CloudTransport`` asks of CloudKit, whose own errors it throws. Tests have another one:
/// without the entitlement there is no CloudKit.
protocol CloudDatabase: Sendable {
    /// Nil when nobody is signed in.
    func account() async throws -> String?
    /// `keys`: only these fields; nil is all.
    func changes(in zone: CKRecordZone.ID, since cursor: Data?, keys: [String]?, limit: Int) async throws -> CloudPage
    func record(_ id: CKRecord.ID) async throws -> CKRecord
    func save(_ record: CKRecord) async throws -> CKRecord
    func remove(_ id: CKRecord.ID) async throws
    func makeZone(_ id: CKRecordZone.ID) async throws
    func removeZone(_ id: CKRecordZone.ID) async throws
    /// Has iCloud tell the person's devices of each change, without a notice they see.
    func subscribe() async throws
}

private struct PrivateDatabase: CloudDatabase {
    let container: CKContainer
    let database: CKDatabase

    init(_ container: CKContainer) {
        self.container = container
        database = container.privateCloudDatabase
    }

    /// Someone may be waiting for it, so now or not at all: by default an operation may wait for a
    /// connection for a week. The resource's time is for a long sound on a slow connection.
    private static var configuration: CKOperation.Configuration {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        return configuration
    }

    private func run<Result: Sendable>(_ body: @Sendable (CKDatabase) async throws -> Result) async throws -> Result {
        try await database.configuredWith(configuration: Self.configuration) { try await body($0) }
    }

    func account() async throws -> String? {
        switch try await container.accountStatus() {
        case .available: try await container.userRecordID().recordName
        case .noAccount, .restricted, .temporarilyUnavailable: nil
        // It couldn't be found out: later again.
        default: throw SyncError.busy(retryAfter: 30)
        }
    }

    func changes(in zone: CKRecordZone.ID, since cursor: Data?, keys: [String]?, limit: Int) async throws -> CloudPage {
        var token: CKServerChangeToken?
        if let cursor {
            token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: cursor)
            if token == nil { throw SyncError.cursorExpired }
        }
        let since = token
        let found = try await run {
            try await $0.recordZoneChanges(inZoneWith: zone, since: since, desiredKeys: keys, resultsLimit: limit)
        }
        return try CloudPage(
            // One that couldn't be fetched fails the page: the cursor must not pass it.
            changed: found.modificationResultsByID.values.map { try $0.get().record },
            removed: found.deletions.map { ($0.recordID, $0.recordType) },
            cursor: NSKeyedArchiver.archivedData(withRootObject: found.changeToken, requiringSecureCoding: true),
            more: found.moreComing)
    }

    func record(_ id: CKRecord.ID) async throws -> CKRecord { try await run { try await $0.record(for: id) } }
    /// Only over the version in its system fields.
    func save(_ record: CKRecord) async throws -> CKRecord { try await run { try await $0.save(record) } }
    func remove(_ id: CKRecord.ID) async throws { _ = try await run { try await $0.deleteRecord(withID: id) } }
    func makeZone(_ id: CKRecordZone.ID) async throws { _ = try await run { try await $0.save(CKRecordZone(zoneID: id)) } }
    func removeZone(_ id: CKRecordZone.ID) async throws { _ = try await run { try await $0.deleteRecordZone(withID: id) } }

    func subscribe() async throws {
        // One name: saving it again changes nothing.
        let subscription = CKDatabaseSubscription(subscriptionID: "changes")
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await run { try await $0.save(subscription) }
    }
}
