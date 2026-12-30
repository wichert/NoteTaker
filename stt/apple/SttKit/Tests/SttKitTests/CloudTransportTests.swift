import CloudKit
import Foundation
import Testing
@testable import SttKit

/// The part of ``CloudTransport`` that can be tried without iCloud. The rest is `apple-eval cloud`.
struct CloudTransportTests {
    private let notifications = NotificationCenter()

    @Test func theTestCloudDoesWhatSyncCountsOn() async throws {
        let cloud = FakeCloud()
        cloud.hand(over: 2)
        try await SyncTransportCheck(cloud, deleteEverything: { cloud.deleteEverything() }).run()
    }

    @Test func aRecordGoesToCloudKitAndBack() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("tekst".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let secret = Data(#"{"title":"Overleg met Jansen"}"#.utf8)
        for kind in [SyncRecordID.Kind.recording, .context, .key, .sound] {
            let id = SyncRecordID(kind: kind, name: UUID().uuidString)
            let ck = try CloudRecord.encode(
                SyncRecord(id: id, content: secret, file: file), id: ScriptedDatabase.id(id))
            // Only what says nothing is readable; the content is encrypted by CloudKit.
            #expect(ck.encryptedValues.allKeys() == ["content"])
            #expect(Set(ck.allKeys()).subtracting(["content"]) == ["schema", "deleted", "file"])
            #expect(ck["content"] == nil)
            #expect(ck["schema"] as? Int == 1 && ck["deleted"] as? Int == 0)

            // `recordChangeTag` is only there once iCloud has saved it, so no tag in this test.
            #expect(CloudRecord.kind(of: ck.recordType) == kind)
        }
        #expect(CloudRecord.kind(of: "Later") == nil)
    }

    /// Emptied: nothing of it may stay behind in iCloud.
    @Test func aDeletedRecordHasNothingLeft() throws {
        let id = SyncRecordID(.recording, UUID())
        let ck = try CloudRecord.encode(SyncRecord(id: id, isDeleted: true), id: ScriptedDatabase.id(id))
        #expect(ck["deleted"] as? Int == 1 && ck["file"] == nil)
        #expect((ck.encryptedValues["content"] as? Data)?.isEmpty == true)
        // Sent, not only left out.
        #expect(Set(ck.changedKeys()).isSuperset(of: ["content", "file", "deleted"]))
    }

    /// A save over a version keeps the system fields that iCloud compares.
    @Test func theTagHoldsTheRecord() throws {
        let id = SyncRecordID(.context, UUID())
        let ck = try CloudRecord.encode(SyncRecord(id: id), id: ScriptedDatabase.id(id))
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        ck.encodeSystemFields(with: coder)
        coder.finishEncoding()
        let tag = SyncTag(version: "a", data: coder.encodedData)
        let over = try CloudRecord.encode(SyncRecord(id: id, tag: tag), id: ScriptedDatabase.id(id))
        #expect(over.recordID == ck.recordID && over.recordType == "Context")
        // Another record's tag, or none at all: never a save over something else.
        #expect(throws: (any Error).self) {
            try CloudRecord.encode(SyncRecord(id: id, tag: tag), id: ScriptedDatabase.id(SyncRecordID(.context, UUID())))
        }
        #expect(throws: (any Error).self) {
            try CloudRecord.encode(SyncRecord(id: id, tag: SyncTag(version: "a")), id: ScriptedDatabase.id(id))
        }
    }

    @Test func iCloudsErrors() {
        func mapped(_ code: CKError.Code, _ info: [String: Any] = [:]) -> SyncError? {
            SyncError.mapped(NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: info)) as? SyncError
        }
        #expect(mapped(.notAuthenticated) == .signedOut)
        #expect(mapped(.networkFailure) == .offline && mapped(.networkUnavailable) == .offline)
        #expect(mapped(.quotaExceeded) == .full)
        #expect(mapped(.serverRecordChanged) == .changed && mapped(.unknownItem) == .gone)
        #expect(mapped(.zoneNotFound) == .zoneGone && mapped(.userDeletedZone) == .zoneGone)
        #expect(mapped(.changeTokenExpired) == .cursorExpired)
        #expect(mapped(.requestRateLimited, [CKErrorRetryAfterKey: 7.0]) == .busy(retryAfter: 7))
        #expect(mapped(.zoneBusy) == .busy(retryAfter: 30))
        // Whatever it is, when iCloud asks to wait.
        #expect(mapped(.internalError, [CKErrorRetryAfterKey: 9.0]) == .busy(retryAfter: 9))
        let id = CKRecord.ID(recordName: "a"), other = CKRecord.ID(recordName: "b")
        #expect(mapped(.partialFailure, [CKPartialErrorsByItemIDKey: [
            id: NSError(domain: CKErrorDomain, code: CKError.batchRequestFailed.rawValue),
            other: NSError(domain: CKErrorDomain, code: CKError.quotaExceeded.rawValue),
        ]]) == .full)
        guard case .failed = mapped(.internalError) else { Issue.record("not failed"); return }
        #expect(SyncError.mapped(NSError(domain: CKErrorDomain, code: CKError.operationCancelled.rawValue)) is CancellationError)
        #expect(SyncError.mapped(SyncError.full) as? SyncError == .full)
    }

    // MARK: On a scripted CloudKit

    @Test func theKeyMakesTheZones() async throws {
        let database = ScriptedDatabase()
        let cloud = CloudTransport(database: database, notifications: notifications)
        _ = try await cloud.account()
        database.saves = [.zoneNotFound]
        // No version comes from a scripted save, so that is as far as this one gets.
        await #expect(throws: SyncError.failed("no version")) { try await cloud.save(SyncRecord(id: .key)) }
        #expect(database.log == ["save Library", "make Sound", "make Library", "save Library"])

        // After a reset of the encrypted data the old zones go first.
        database.log = []
        database.saves = [.zoneNotFound]
        database.isReset = true
        await #expect(throws: SyncError.failed("no version")) { try await cloud.save(SyncRecord(id: .key)) }
        #expect(database.log == [
            "save Library", "unmake Sound", "unmake Library", "make Sound", "make Library", "save Library",
        ])
    }

    /// Only a new key brings a zone back: ``LibrarySync`` has to see that everything was deleted.
    @Test func aDeletedZoneStaysDeleted() async throws {
        let database = ScriptedDatabase()
        let cloud = CloudTransport(database: database, notifications: notifications)
        _ = try await cloud.account()
        let ck = try CloudRecord.encode(SyncRecord(id: .key), id: ScriptedDatabase.id(.key))
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        ck.encodeSystemFields(with: coder)
        coder.finishEncoding()
        database.saves = [.userDeletedZone]
        await #expect(throws: SyncError.zoneGone) {
            try await cloud.save(SyncRecord(id: .key, tag: SyncTag(version: "a", data: coder.encodedData)))
        }
        database.saves = [.zoneNotFound, .userDeletedZone]
        for kind in [SyncRecordID.Kind.recording, .sound] {
            await #expect(throws: SyncError.zoneGone) { try await cloud.save(SyncRecord(id: SyncRecordID(kind, UUID()))) }
        }
        #expect(database.log == ["save Library", "save Library", "save Sound"])
    }

    /// Someone else signs in halfway a round: nothing goes to their iCloud.
    @Test func nothingGoesToAnAccountThatWasNotChecked() async throws {
        let database = ScriptedDatabase()
        let cloud = CloudTransport(database: database, notifications: notifications)
        await #expect(throws: SyncError.busy(retryAfter: 2)) { try await cloud.save(SyncRecord(id: .key)) }
        #expect(try await cloud.account() == "person")
        notifications.post(name: .CKAccountChanged, object: nil)
        await #expect(throws: SyncError.busy(retryAfter: 2)) { try await cloud.save(SyncRecord(id: .key)) }
        await #expect(throws: SyncError.busy(retryAfter: 2)) { try await cloud.remove(.key) }
        await #expect(throws: SyncError.busy(retryAfter: 2)) { try await cloud.record(.key) }
        await #expect(throws: SyncError.busy(retryAfter: 2)) { try await cloud.changes(in: .library, since: nil) { _ in } }
        #expect(database.log.isEmpty)
        database.person = nil
        await #expect(throws: SyncError.signedOut) { try await cloud.account() }
    }

    /// The cursor is only asked for after what came before it was taken in.
    @Test func pagesAreTakenOneByOne() async throws {
        let database = ScriptedDatabase()
        database.pages = 3
        let cloud = CloudTransport(database: database, notifications: notifications)
        _ = try await cloud.account()
        await #expect(throws: CancellationError.self) {
            try await cloud.changes(in: .library, since: nil) { page in
                if page.cursor == Data("2".utf8) { throw CancellationError() }
            }
        }
        #expect(database.log == ["changes Library -", "changes Library 1"])
        database.log = []
        try await cloud.changes(in: .sound, since: Data("1".utf8)) { _ in }
        try await cloud.changes(in: .sound, since: Data("2".utf8)) { _ in }
        // Without the sounds themselves; and iCloud is asked once to tell of changes.
        #expect(database.log == [
            "changes Sound 1 schema,deleted", "changes Sound 2 schema,deleted", "subscribe",
            "changes Sound 2 schema,deleted",
        ])
    }
}

private final class ScriptedDatabase: CloudDatabase, @unchecked Sendable {
    var person: String? = "person"
    var saves: [CKError.Code] = []
    var isReset = false
    var pages = 1
    var log: [String] = []

    static func id(_ id: SyncRecordID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.name, zoneID: CKRecordZone.ID(zoneName: id.zone.rawValue))
    }

    func account() async throws -> String? { person }

    func changes(in zone: CKRecordZone.ID, since cursor: Data?, keys: [String]?, limit: Int) async throws -> CloudPage {
        let since = cursor.map { String(decoding: $0, as: UTF8.self) }
        log.append((["changes", zone.zoneName, since ?? "-"] + (keys.map { [$0.joined(separator: ",")] } ?? [])).joined(separator: " "))
        let page = (since.flatMap { Int($0) } ?? 0) + 1
        return CloudPage(changed: [], removed: [], cursor: Data("\(page)".utf8), more: page < pages)
    }

    func record(_ id: CKRecord.ID) async throws -> CKRecord { throw CKError(.unknownItem) }

    func save(_ record: CKRecord) async throws -> CKRecord {
        log.append("save \(record.recordID.zoneID.zoneName)")
        guard !saves.isEmpty else { return record }
        throw NSError(
            domain: CKErrorDomain, code: saves.removeFirst().rawValue,
            userInfo: isReset ? [CKErrorUserDidResetEncryptedDataKey: true] : [:])
    }

    func remove(_ id: CKRecord.ID) async throws { log.append("remove") }
    func makeZone(_ id: CKRecordZone.ID) async throws { log.append("make \(id.zoneName)") }
    func removeZone(_ id: CKRecordZone.ID) async throws { log.append("unmake \(id.zoneName)") }
    func subscribe() async throws { log.append("subscribe") }
}
