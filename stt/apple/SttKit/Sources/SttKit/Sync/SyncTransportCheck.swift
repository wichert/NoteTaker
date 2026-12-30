import Foundation

/// What ``LibrarySync`` counts on in a ``SyncTransport``, tried out one by one: in the tests on
/// ``FakeCloud``, and with `apple-eval cloud` on iCloud itself, so the two stay alike.
public struct SyncTransportCheck: Sendable {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    private let transport: any SyncTransport
    /// The person deletes the app's data.
    private let deleteEverything: @Sendable () async throws -> Void
    private let step: @Sendable (String) -> Void

    public init(
        _ transport: any SyncTransport, deleteEverything: @escaping @Sendable () async throws -> Void,
        step: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.transport = transport
        self.deleteEverything = deleteEverything
        self.step = step
    }

    /// Its zones have to be new, or gone.
    public func run() async throws {
        step("the account")
        let account = try await transport.account()
        try await expect("the same account", transport.account() == account && !account.isEmpty)

        step("nothing there yet")
        try await throwing(.zoneGone) { _ = try await seen(in: .library, since: nil) }
        try await throwing(.zoneGone) { _ = try await seen(in: .sound, since: nil) }
        try await expect("no key", transport.record(.key) == nil)
        try await transport.remove(SyncRecordID(.recording, UUID()))

        step("a record of each kind")
        let id = SyncRecordID(.recording, UUID())
        // Hardly to be made smaller, and as long as a long meeting's.
        let text = Data((0..<2_000_000).map { _ in UInt8.random(in: 0...255) })
        let words = Data(String(repeating: "wéinig woorden ", count: 100_000).utf8)
        // The key makes the zones, and nothing else does.
        try await throwing(.zoneGone) { _ = try await save(id, Data("één".utf8), file: text) }
        let key = Data((0..<32).map { UInt8($0) })
        _ = try await save(.key, key)
        try await expect("room for sounds", seen(in: .sound, since: nil).changed.isEmpty)
        let first = try await save(id, Data("één".utf8), file: text)
        _ = try await save(SyncRecordID(.context, UUID()), words)
        let there = try await one(id)
        try expect("the content, encrypted and back", there.content == Data("één".utf8))
        try expect("the file", there.data == text)
        try expect("the version that was saved", there.tag?.version == first.version)
        try expect("the schema", there.schema == SyncRecord.schema && !there.isDeleted)
        try await expect("the key", one(.key).content == key)

        step("what changed")
        let (all, removed, cursor) = try await seen(in: .library, since: nil)
        try expect("all three", Set(all.keys.map(\.kind)) == [.recording, .context, .key] && removed.isEmpty)
        try expect("with content and file", all[id]?.data == text && all.values.contains { $0.content == words })
        try expect("with the version that was saved", all[id]?.tag?.version == first.version)
        try await expect("nothing after that", seen(in: .library, since: cursor).changed.isEmpty)

        step("over another version")
        try await throwing(.changed) { _ = try await save(id, Data("nieuw".utf8)) }
        let second = try await save(id, Data("twee".utf8), file: Data("tekst".utf8), over: first)
        try await throwing(.changed) { _ = try await save(id, Data("oud".utf8), over: first) }
        // Also with the version as it came in, not only as it was saved.
        let (next, _, cursor2) = try await seen(in: .library, since: cursor)
        try expect("only that one", next.count == 1 && next[id]?.data == Data("tekst".utf8))
        try expect("its version", next[id]?.tag?.version == second.version)
        let third = try await save(id, Data("drie".utf8), file: Data("tekst".utf8), over: next[id]?.tag)

        step("deleted by a person")
        let deleted = try await transport.save(SyncRecord(id: id, isDeleted: true, tag: third))
        let empty = try await one(id)
        try expect("marked", empty.isDeleted && empty.tag?.version == deleted.version)
        try expect("emptied", empty.content.isEmpty && empty.data == nil)
        let (marked, none, cursor3) = try await seen(in: .library, since: cursor2)
        try expect("the others see it", marked[id]?.isDeleted == true && marked[id]?.data == nil && none.isEmpty)
        let back = try await save(id, Data("terug".utf8), file: Data("tekst".utf8), over: marked[id]?.tag)

        step("really gone")
        try await transport.remove(id)
        try await transport.remove(id)
        try await expect("no record", transport.record(id) == nil)
        try await throwing(.gone) { _ = try await save(id, Data("weg".utf8), over: back) }
        let (_, gone, cursor4) = try await seen(in: .library, since: cursor3)
        try expect("the others see that", gone == [id])
        _ = try await save(id, Data("opnieuw".utf8))
        try await expect("sent again", seen(in: .library, since: cursor4).changed[id]?.content == Data("opnieuw".utf8))

        step("a sound")
        let sound = SyncRecordID(.sound, id.uuid!)
        _ = try await save(sound, Data(), file: text)
        let (sounds, _, cursor5) = try await seen(in: .sound, since: nil)
        try expect("told of without its file", Array(sounds.keys) == [sound] && sounds[sound]?.data == nil)
        try await expect("the file when asked", one(sound).data == text)
        try await throwing(.changed) { _ = try await save(sound, Data(), file: text) }
        try await transport.remove(sound)
        try await expect("gone", seen(in: .sound, since: cursor5).removed == [sound])

        step("all data deleted")
        let last = try await one(.key).tag
        try await deleteEverything()
        try await throwing(.zoneGone) { _ = try await seen(in: .library, since: cursor4) }
        try await throwing(.zoneGone) { _ = try await seen(in: .library, since: nil) }
        try await expect("no key", transport.record(.key) == nil)
        try await throwing(.zoneGone) { _ = try await save(.key, key, over: last) }
        try await throwing(.zoneGone) { _ = try await save(id, Data("te laat".utf8)) }
        try await throwing(.zoneGone) { _ = try await save(sound, Data(), file: text) }

        step("and turned on again")
        let other = Data(key.reversed())
        _ = try await save(.key, other)
        try await expect("only the key", seen(in: .library, since: nil).changed.map(\.key) == [.key])
        // Nothing in iCloud's answers says that these are from before that; the key does. Versions
        // don't either: iCloud gives the new zone's records the same ones again, and then takes a
        // save over one from before. So LibrarySync looks at the key first.
        try await throwing(.cursorExpired) { _ = try await seen(in: .library, since: cursor4) }
        try await throwing(.cursorExpired) { _ = try await seen(in: .sound, since: cursor5) }
        try await throwing(.gone) { _ = try await save(id, Data("oud".utf8), over: back) }
        try await expect("another key", one(.key).content == other)
    }

    // MARK: Helpers

    private struct Seen: Sendable {
        var schema: Int
        var isDeleted: Bool
        var content: Data
        var data: Data?
        var tag: SyncTag?

        init(_ record: SyncRecord) throws {
            schema = record.schema
            isDeleted = record.isDeleted
            content = record.content
            data = try record.file.map { try Data(contentsOf: $0) }
            tag = record.tag
        }
    }

    private actor Pages {
        var changed: [SyncRecordID: Seen] = [:]
        var removed: Set<SyncRecordID> = []
        var cursor = Data()

        func add(_ changes: SyncChanges) throws {
            for record in changes.changed { changed[record.id] = try Seen(record) }
            removed.formUnion(changes.removed)
            cursor = changes.cursor
        }
    }

    private func seen(
        in zone: SyncZone, since cursor: Data?
    ) async throws -> (changed: [SyncRecordID: Seen], removed: Set<SyncRecordID>, cursor: Data) {
        let pages = Pages()
        try await transport.changes(in: zone, since: cursor) { try await pages.add($0) }
        return await (pages.changed, pages.removed, pages.cursor)
    }

    private func one(_ id: SyncRecordID) async throws -> Seen {
        guard let record = try await transport.record(id) else { throw Failure(description: "no \(id.kind)") }
        defer { if let file = record.file { try? FileManager.default.removeItem(at: file) } }
        return try Seen(record)
    }

    private func save(
        _ id: SyncRecordID, _ content: Data, file: Data? = nil, over tag: SyncTag? = nil
    ) async throws -> SyncTag {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try file?.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await transport.save(
            SyncRecord(id: id, content: content, file: file == nil ? nil : url, tag: tag))
    }

    private func expect(_ what: String, _ holds: Bool) throws {
        if !holds { throw Failure(description: "not so: \(what)") }
    }

    private func throwing(_ expected: SyncError, _ body: () async throws -> Void) async throws {
        do { try await body() } catch let error as SyncError where error == expected { return } catch {
            throw Failure(description: "\(error) instead of \(expected)")
        }
        throw Failure(description: "no error instead of \(expected)")
    }
}
