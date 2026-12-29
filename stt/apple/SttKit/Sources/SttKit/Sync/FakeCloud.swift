import Foundation

/// An iCloud for tests: several libraries on one `FakeCloud` are one person's devices. With a
/// `folder` it is kept there, and shared by every app that names that folder (Debug builds).
public final class FakeCloud: SyncTransport, @unchecked Sendable {
    private struct Stored: Codable {
        var kind: SyncRecordID.Kind
        var name: String
        var version: Int
        /// Nil: it was removed.
        var content: Data?
        var isDeleted = false
        var schema = SyncRecord.schema
        var hasFile = false

        var id: SyncRecordID { SyncRecordID(kind: kind, name: name) }
        var fileName: String { "\(kind.rawValue)-\(name)-\(version)" }
    }

    private struct Content: Codable {
        var account = "person"
        /// Changes when the person deletes the app's data.
        var zones = 0
        /// Zones that were made, by their name.
        var made: Set<String> = []
        var version = 0
        var records: [Stored] = []
    }

    private let lock = NSLock()
    private var content = Content()
    private let folder: URL
    private let isShared: Bool
    private var error: SyncError?
    private var delay: Duration = .zero
    private var beforeSave: (@Sendable (SyncRecord) async throws -> Void)?
    private var beforeRecord: (@Sendable (SyncRecordID) async -> Void)?
    private var batch = 50

    public init(folder: URL? = nil) {
        isShared = folder != nil
        self.folder = folder ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeCloud-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    // MARK: What a test sets

    /// Every call fails with this until it is nil again.
    public func fail(with error: SyncError?) { lock.withLock { self.error = error } }
    public func respond(after delay: Duration) { lock.withLock { self.delay = delay } }
    public func hand(over batch: Int) { lock.withLock { self.batch = batch } }
    /// Called before each save, to do something in between or to refuse it.
    public func onSave(_ action: (@Sendable (SyncRecord) async throws -> Void)?) { lock.withLock { beforeSave = action } }
    /// Called before each single record is given.
    public func onRecord(_ action: (@Sendable (SyncRecordID) async -> Void)?) { lock.withLock { beforeRecord = action } }
    public func signIn(as account: String) { change { $0.account = account } }

    /// The person deletes the app's data in the system's settings.
    public func deleteEverything() {
        change { content in
            content.zones += 1
            content.made = []
            content.records = []
        }
    }

    /// The records there are, without those removed.
    public func records(_ kind: SyncRecordID.Kind) -> [SyncRecord] {
        change { content in content.records.filter { $0.kind == kind && $0.content != nil }.map(record) }
    }

    // MARK: Transport

    public func account() async throws -> String {
        try await answer()
        return change { $0.account }
    }

    public func changes(
        in zone: SyncZone, since cursor: Data?, _ take: @Sendable (SyncChanges) async throws -> Void
    ) async throws {
        try await answer()
        var after = 0
        let (zones, made) = change { ($0.zones, $0.made.contains(zone.rawValue)) }
        if let cursor {
            let parts = String(decoding: cursor, as: UTF8.self).split(separator: "/").compactMap { Int($0) }
            guard parts.count == 2 else { throw SyncError.cursorExpired }
            // iCloud doesn't say that the zone is another one (`apple-eval cloud`).
            guard parts[0] == zones else { throw made ? SyncError.cursorExpired : .zoneGone }
            after = parts[1]
        }
        guard made else { throw SyncError.zoneGone }
        while true {
            let (part, size) = (change { content in
                content.records.filter { $0.id.zone == zone && $0.version > after }.sorted { $0.version < $1.version }
            }, lock.withLock { batch })
            let now = part.prefix(size)
            if let last = now.last { after = last.version }
            try await take(SyncChanges(
                // iCloud gives a page in no order; the key last is the hardest one.
                changed: (now.filter { $0.kind != .key } + now.filter { $0.kind == .key }).filter { $0.content != nil }.map(record).map {
                    var found = $0
                    if zone == .sound { found.file = nil }
                    return found
                },
                removed: now.filter { $0.content == nil }.map(\.id),
                cursor: Data("\(zones)/\(after)".utf8)))
            if part.count <= size { return }
        }
    }

    public func record(_ id: SyncRecordID) async throws -> SyncRecord? {
        try await answer()
        await lock.withLock { beforeRecord }?(id)
        guard var found = (change { content in content.records.first { $0.id == id && $0.content != nil }.map(record) })
        else { return nil }
        // The caller's own copy.
        if let file = found.file {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: file, to: copy)
            found.file = copy
        }
        return found
    }

    public func save(_ record: SyncRecord) async throws -> SyncTag {
        try await answer()
        try await lock.withLock { beforeSave }?(record)
        return try change { content in
            let i = content.records.firstIndex { $0.id == record.id }
            let there = i.map { content.records[$0] }.flatMap { $0.content == nil ? nil : $0 }
            if let there {
                guard record.tag?.version == String(there.version) else { throw SyncError.changed }
            } else if record.tag != nil, !content.made.isEmpty {
                throw SyncError.gone
            }
            if record.id == .key, record.tag == nil { content.made = Set(SyncZone.allCases.map(\.rawValue)) }
            guard !content.made.isEmpty else { throw SyncError.zoneGone }
            content.version += 1
            let new = Stored(
                kind: record.id.kind, name: record.id.name, version: content.version, content: record.content,
                isDeleted: record.isDeleted, schema: record.schema, hasFile: record.file != nil)
            if let file = record.file { try FileManager.default.copyItem(at: file, to: self.file(of: new)) }
            if let i {
                try? FileManager.default.removeItem(at: self.file(of: content.records[i]))
                content.records[i] = new
            } else {
                content.records.append(new)
            }
            return SyncTag(version: String(new.version))
        }
    }

    public func remove(_ id: SyncRecordID) async throws {
        try await answer()
        change { content in
            guard let i = content.records.firstIndex(where: { $0.id == id && $0.content != nil }) else { return }
            try? FileManager.default.removeItem(at: file(of: content.records[i]))
            content.version += 1
            content.records[i] = Stored(kind: id.kind, name: id.name, version: content.version, content: nil)
        }
    }

    // MARK: Keeping it

    private func answer() async throws {
        let (delay, error) = lock.withLock { (delay, error) }
        if delay > .zero { try await Task.sleep(for: delay) }
        if let error { throw error }
    }

    private func file(of stored: Stored) -> URL { folder.appendingPathComponent(stored.fileName) }

    private func record(_ s: Stored) -> SyncRecord {
        SyncRecord(
            id: s.id, schema: s.schema, isDeleted: s.isDeleted, content: s.content ?? Data(),
            file: s.hasFile ? file(of: s) : nil, tag: SyncTag(version: String(s.version)))
    }

    /// Reads or changes the content; with a shared folder, as it is on disk, one app at a time.
    @discardableResult
    private func change<T>(_ body: (inout Content) throws -> T) rethrows -> T {
        try lock.withLock {
            guard isShared else { return try body(&content) }
            let guardFile = open(folder.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
            flock(guardFile, LOCK_EX)
            defer { close(guardFile) }
            let url = folder.appendingPathComponent("cloud.json")
            let before = try? Data(contentsOf: url)
            content = before.flatMap { try? JSONDecoder().decode(Content.self, from: $0) } ?? Content()
            defer {
                if let after = try? JSONEncoder().encode(content), after != before { try? after.write(to: url, options: .atomic) }
            }
            return try body(&content)
        }
    }
}
