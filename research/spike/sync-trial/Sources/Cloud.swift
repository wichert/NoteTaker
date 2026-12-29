import CloudKit
import Foundation

/// Sends a record of a transcript's size through the person's private iCloud database, and logs
/// how long one from the other device took to come in. Only in the Development environment, in a
/// zone of its own ("Trial").
final class Cloud: NSObject, CKSyncEngineDelegate, Sendable {
    static let isAvailable = (Bundle.main.object(forInfoDictionaryKey: "SyncTrialCloud") as? String) == "YES"
    private static let zone = CKRecordZone.ID(zoneName: "Trial")
    private static let stateFile = URL.applicationSupportDirectory.appending(path: "sync-trial-engine.json")

    private let log: Log
    private let device: String
    private let engineBox = Box<CKSyncEngine?>(nil)

    /// `automatic`: the system decides when to send and fetch. Otherwise only the buttons and
    /// the app's own timer do.
    @MainActor init(log: Log, automatic: Bool) {
        self.log = log
        device = log.device
        super.init()
        try? FileManager.default.createDirectory(at: .applicationSupportDirectory, withIntermediateDirectories: true)
        let stored = (try? Data(contentsOf: Self.stateFile))
            .flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(
            database: CKContainer(identifier: "iCloud.biz.simplon.notetaker").privateCloudDatabase,
            stateSerialization: stored, delegate: self)
        configuration.automaticallySync = automatic
        let engine = CKSyncEngine(configuration)
        engineBox.value = engine
        if stored == nil { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zone))]) }
        log.add("cloud", ["automatic": automatic, "first": stored == nil])
    }

    private func note(_ event: String, _ values: [String: any Sendable] = [:]) {
        Task { @MainActor in log.add(event, values) }
    }

    /// `now`: also asks the engine to send at once; otherwise it is left to the system.
    func send(now: Bool) async {
        guard let engine = engineBox.value else { return }
        let id = CKRecord.ID(recordName: "\(device)|\(Date.now.timeIntervalSince1970)", zoneID: Self.zone)
        engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        note("queued")
        guard now else { return }
        await timed("send_now") { try await engine.sendChanges() }
    }

    func fetch() async {
        guard let engine = engineBox.value else { return }
        await timed("fetch_now") { try await engine.fetchChanges() }
    }

    private func timed(_ event: String, _ work: () async throws -> Void) async {
        let began = Date.now
        var failure = ""
        do { try await work() } catch { failure = "\(error)" }
        note(event, ["seconds": Date.now.timeIntervalSince(began), "error": failure])
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            let record = CKRecord(recordType: "Trial", recordID: id)
            let body = URL.temporaryDirectory.appending(path: "trial-\(UUID().uuidString)")
            // About an hour's transcript.
            guard (try? Data((0..<2_000_000).map { _ in UInt8.random(in: 32...126) }).write(to: body)) != nil
            else { return nil }
            record["body"] = CKAsset(fileURL: body)
            return record
        }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            try? JSONEncoder().encode(update.stateSerialization).write(to: Self.stateFile, options: .atomic)
        case .accountChange(let change):
            note("account", ["change": "\(change.changeType)".components(separatedBy: "(")[0]])
        case .fetchedRecordZoneChanges(let changes):
            for record in changes.modifications.map(\.record) {
                // "<device>|<sent at>": how long it took from there to here.
                let parts = record.recordID.recordName.split(separator: "|")
                guard parts.count == 2, parts[0] != device, let sent = Double(parts[1]) else { continue }
                let now = Date.now
                note("received", [
                    "seconds": now.timeIntervalSince1970 - sent,
                    // From iCloud's own time of saving: without the time it took to send.
                    "since_saved": now.timeIntervalSince(record.modificationDate ?? now),
                    "asset": (record["body"] as? CKAsset)?.fileURL != nil,
                ])
            }
        case .sentRecordZoneChanges(let sent):
            for record in sent.savedRecords {
                let at = record.recordID.recordName.split(separator: "|").last.flatMap { Double($0) } ?? 0
                note("sent", ["seconds": Date.now.timeIntervalSince1970 - at])
            }
            for failed in sent.failedRecordSaves { note("send_failed", ["error": "\(failed.error.code)"]) }
        case .sentDatabaseChanges(let sent):
            for failed in sent.failedZoneSaves { note("zone_failed", ["error": "\(failed.error.code)"]) }
        case .willFetchChanges(let will): note("fetching", ["reason": "\(will.context.reason)"])
        default: break
        }
    }
}

/// The engine, made after `self`.
final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
