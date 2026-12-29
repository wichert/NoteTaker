import CryptoKit
import Foundation
import Network
import Testing
import dnssd
@testable import SttKit

private let key = Data(repeating: 7, count: 32)
private let otherKey = Data(repeating: 8, count: 32)

private func recorder(
    _ name: String, id: UUID = UUID(), startedAt: Date = Date(timeIntervalSince1970: 1_798_000_000),
    isSettled: Bool = false
) -> NearbyRecorder {
    NearbyRecorder(device: RecordingDevice(id: id, name: name), startedAt: startedAt, isSettled: isSettled)
}

/// Reads a look until a list satisfies `wanted`. Nil when the look ends without one.
private func first(
    of look: AsyncStream<[NearbyRecorder]>, where wanted: ([NearbyRecorder]) -> Bool = { _ in true }
) async -> [NearbyRecorder]? {
    for await list in look where wanted(list) { return list }
    return nil
}

/// What others nearby can see of a recording, and that only the person's devices can read it.
struct SealedAnnouncementTests {
    private let sealingKey = Announcement.sealingKey(from: key)

    private func roundTrip(_ announcement: Announcement) throws -> Announcement? {
        // Through the bytes that go over the network.
        Announcement(NWTXTRecord(try announcement.sealed(with: sealingKey).data), key: sealingKey)
    }

    @Test(arguments: ["ada", "", "Wichert's iPhone", "Zoë’s 📱 電話", "a=b\"\\\n\0"], [true, false])
    func isReadBackExactly(name: String, isSettled: Bool) throws {
        let one = Announcement(
            recorder: recorder(name, startedAt: Date(), isSettled: isSettled),
            renewedAt: Date(timeIntervalSince1970: 1_798_000_060.123)
        )
        let read = try #require(try roundTrip(one))
        #expect(read.recorder.device == one.recorder.device)
        #expect(read.recorder.isSettled == isSettled)
        #expect(abs(read.recorder.startedAt.timeIntervalSince(one.recorder.startedAt)) < 0.001)
        #expect(abs(read.renewedAt.timeIntervalSince(one.renewedAt)) < 0.001)
    }

    @Test func someoneElsesIsIgnored() throws {
        let sealed = try Announcement(recorder: recorder("ada"), renewedAt: .now).sealed(with: sealingKey)
        #expect(Announcement(sealed, key: Announcement.sealingKey(from: otherKey)) == nil)
        // The shared key itself isn't used for sealing.
        #expect(Announcement(sealed, key: SymmetricKey(data: key)) == nil)
    }

    @Test func showsNothingReadable() throws {
        let one = Announcement(recorder: recorder("Wichert's iPhone"), renewedAt: .now)
        let (a, b) = (try one.sealed(with: sealingKey), try one.sealed(with: sealingKey))
        #expect(a.data.range(of: Data("Wichert".utf8)) == nil)
        #expect(a != b)
    }

    @Test(arguments: [
        String(repeating: "x", count: 5000), String(repeating: "é", count: 300),
        String(repeating: "👩‍👩‍👧‍👦", count: 40), "x" + String(repeating: "電", count: 200),
    ])
    func aLongNameIsCutAndFits(name: String) throws {
        let record = try Announcement(recorder: recorder(name), renewedAt: .now).sealed(with: sealingKey)
        #expect(record.data.count < 400)
        for (entry, value) in record.dictionary {
            #expect(entry.utf8.count + 1 + value.utf8.count <= 255)
        }
        let read = try #require(Announcement(NWTXTRecord(record.data), key: sealingKey)).recorder.device.name
        // Whole characters, and as many as fit.
        #expect(Array(read) == Array(name.prefix(read.count)))
        #expect(read.utf8.count <= 200)
        #expect(read.utf8.count + String(name.first!).utf8.count + 3 > 200)
    }

    @Test func garbageIsIgnored() throws {
        let good = try Announcement(recorder: recorder("ada"), renewedAt: .now).sealed(with: sealingKey)
        let text = try #require(good["0"])
        let garbage: [NWTXTRecord] = [
            NWTXTRecord(), NWTXTRecord(["id": "x"]), NWTXTRecord(["0": ""]), NWTXTRecord(["0": "%%% é"]),
            NWTXTRecord(["0": "AAAA"]), NWTXTRecord(["1": text]), NWTXTRecord(["0": String(text.dropLast(4))]),
            NWTXTRecord(["0": text, "1": "AAAA"]), NWTXTRecord(Data([5, 1, 2])),
            NWTXTRecord(Data((0..<300).map { UInt8(truncatingIfNeeded: $0 * 37) })),
        ]
        for record in garbage {
            #expect(Announcement(record, key: sealingKey) == nil)
        }
        // Sealed with the key, but not an announcement: too short, and a name that isn't text.
        for content in [Data(), Data(count: 32), Data(count: 33) + [0xFF, 0xFE]] {
            let text = try ChaChaPoly.seal(content, using: sealingKey).combined
                .base64EncodedString(options: [.base64URLAlphabet, .omitPaddingCharacter])
            #expect(Announcement(NWTXTRecord(["0": text]), key: sealingKey) == nil)
        }
    }
}

/// Which announcements count.
struct AnnouncementListTests {
    private let now = Date(timeIntervalSince1970: 1_798_001_000)
    private let me = UUID()

    private func others(_ all: [Announcement]) -> [NearbyRecorder] {
        Announcement.others(in: all, me: me, now: now, staleAfter: 180)
    }

    private func announcement(_ recorder: NearbyRecorder, age: TimeInterval) -> Announcement {
        Announcement(recorder: recorder, renewedAt: now - age)
    }

    @Test func leavesOutThisDevice() {
        let ada = recorder("ada")
        #expect(others([announcement(recorder("me", id: me), age: 0), announcement(ada, age: 0)]) == [ada])
    }

    @Test(arguments: [(0.0, true), (180, true), (181, false), (-180, true), (-181, false), (.nan, false)])
    func leavesOutWhatWasNotRenewed(age: TimeInterval, counts: Bool) {
        #expect(others([announcement(recorder("ada"), age: age)]).isEmpty != counts)
    }

    @Test func takesTheNewestOfADevice() {
        let id = UUID()
        let crashed = announcement(recorder("ada", id: id, startedAt: now - 900), age: 100)
        let again = announcement(recorder("ada", id: id, startedAt: now - 20), age: 20)
        #expect(others([crashed, again]) == [again.recorder])
        #expect(others([again, crashed]) == [again.recorder])
    }

    @Test func anOldOneDoesNotHideANewOne() {
        let id = UUID()
        let new = announcement(recorder("ada", id: id), age: 1)
        #expect(others([announcement(recorder("ada", id: id), age: 800), new]) == [new.recorder])
        #expect(others([announcement(recorder("bob"), age: -900), new]) == [new.recorder])
    }

    @Test func isInTheOrderOfTheirStart() {
        let ages: KeyValuePairs = ["c": 10.0, "a": 30, "b": 20]
        let list = ages.map { announcement(recorder($0.key, startedAt: now - $0.value), age: 0) }
        #expect(others(list).map(\.device.name) == ["a", "b", "c"])
    }
}

/// The look itself, and the room that other tests use.
struct FakeAirspaceTests {
    private let air = FakeAirspace()
    private let ada = recorder("ada")
    private let phone = recorder("iPhone")

    @Test func devicesSeeEachOtherButNotThemselves() async {
        let (a, b) = (air.presence(), air.presence())
        a.announce(ada, key: key)
        b.announce(phone, key: key)
        #expect(await first(of: a.look(for: .seconds(5), me: ada.device.id, key: key)) == [phone])
        #expect(await first(of: b.look(for: .seconds(5), me: phone.device.id, key: key)) == [ada])
        #expect(await first(of: b.look(for: .milliseconds(20), me: phone.device.id, key: otherKey)) == nil)
    }

    @Test func aLookTellsEveryChangeOnce() async throws {
        let (a, b) = (air.presence(), air.presence())
        var settled = ada
        settled.isSettled = true
        var lists: [[NearbyRecorder]] = []
        a.announce(ada, key: key)
        // Long enough for a busy machine: it is left at the last change.
        for await list in b.look(for: .seconds(60), me: phone.device.id, key: key) {
            lists.append(list)
            if list.isEmpty { break }
            // The same again isn't a change.
            if lists.count == 1 { a.announce(ada, key: key); a.announce(settled, key: key) }
            if lists.count == 2 { a.stopAnnouncing() }
        }
        #expect(lists == [[ada], [settled], []])
        while air.looks != 0 { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func aLookThatIsNotReadAnyMoreStops() async throws {
        let b = air.presence()
        let reader = Task {
            for await _ in b.look(for: .seconds(60), me: phone.device.id, key: key) {}
        }
        _ = b.look(for: .seconds(60), me: phone.device.id, key: key)
        while air.looks != 1 { try await Task.sleep(for: .milliseconds(5)) }
        reader.cancel()
        await reader.value
        while air.looks != 0 { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func withADelayItIsSeenLater() async {
        air.delay = .seconds(3)
        let (a, b) = (air.presence(), air.presence())
        a.announce(ada, key: key)
        #expect(await first(of: b.look(for: .milliseconds(20), me: phone.device.id, key: key)) == nil)
        #expect(await first(of: b.look(for: .seconds(60), me: phone.device.id, key: key)) == [ada])
        // Stopped before anybody saw it.
        a.stopAnnouncing()
        air.delay = .milliseconds(300)
        a.announce(recorder("ada", id: ada.device.id, isSettled: true), key: key)
        a.stopAnnouncing()
        #expect(await first(of: b.look(for: .milliseconds(800), me: phone.device.id, key: key)) == nil)
    }

    @Test func withoutPermissionNobodyIsSeen() async {
        let (a, b) = (air.presence(), air.presence())
        #expect(await a.requestPermission() == true)
        air.permission = false
        a.announce(ada, key: key)
        #expect(await a.requestPermission() == false)
        #expect(await first(of: b.look(for: .milliseconds(20), me: phone.device.id, key: key)) == nil)
        air.permission = nil
        #expect(await a.requestPermission() == nil)
    }

    @Test func aCrashIsSeenUntilItIsStale() async {
        let b = air.presence()
        air.leaveBehind(ada, key: key, renewedAt: .now - 600)
        #expect(await first(of: b.look(for: .milliseconds(20), me: phone.device.id, key: key)) == nil)
        // One that goes stale during the look leaves the list.
        air.leaveBehind(ada, key: key, renewedAt: .now - 175)
        var lists: [[NearbyRecorder]] = []
        for await list in b.look(for: .seconds(30), me: phone.device.id, key: key) {
            lists.append(list)
            if list.isEmpty { break }
        }
        #expect(lists == [[ada], []])
    }

    /// A limit far above what a busy machine needs, and far below the look asked for.
    @Test(.timeLimit(.minutes(1))) func aLookCanBeMadeShorter() async {
        air.longestLook = .milliseconds(20)
        #expect(await first(of: air.presence().look(for: .seconds(3600), me: UUID(), key: key)) == nil)
    }
}

/// Of its own for each test, so nothing else on the network is in it. At most 15 characters.
private func newServiceType() -> String { "_nt" + UUID().uuidString.prefix(8).lowercased() + "._tcp" }

/// The shared queue hears nothing for as long as other tests keep all its threads busy.
private func ownQueue() -> DispatchQueue { DispatchQueue(label: "PresenceTests") }

/// Whether Bonjour works at all from this process, found out without `BonjourPresence`, so that a
/// mistake in that can't make its tests skip themselves.
private enum Loopback {
    static let works = Task {
        let type = newServiceType()
        guard let listener = try? NWListener(using: .tcp) else { return false }
        listener.service = NWListener.Service(name: "probe", type: type)
        listener.newConnectionHandler = { $0.cancel() }
        let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
        let (found, continuation) = AsyncStream<Bool>.makeStream()
        browser.browseResultsChangedHandler = { results, _ in
            if !results.isEmpty { continuation.yield(true) }
        }
        listener.start(queue: ownQueue())
        browser.start(queue: ownQueue())
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            continuation.yield(false)
        }
        defer {
            timeout.cancel()
            listener.cancel()
            browser.cancel()
        }
        for await answer in found { return answer }
        return false
    }
}

/// One service of a test, put on one interface only. `NWListener` can't do that for two at once with
/// the same name.
private final class ServiceOnInterface {
    private var service: DNSServiceRef?

    init(name: String, type: String, record: NWTXTRecord, interface: Int) {
        let data = record.data
        data.withUnsafeBytes {
            _ = DNSServiceRegister(
                &service, 0, UInt32(interface), name, type, nil, nil, UInt16(9999).bigEndian,
                UInt16(data.count), $0.baseAddress, nil, nil
            )
        }
    }

    deinit { if let service { DNSServiceRefDeallocate(service) } }
}

/// The network this device is on, next to the loopback that is always there.
private func networkInterface() async -> Int? {
    let monitor = NWPathMonitor()
    defer { monitor.cancel() }
    let (paths, path) = AsyncStream<NWPath>.makeStream()
    monitor.pathUpdateHandler = { path.yield($0) }
    monitor.start(queue: ownQueue())
    for await path in paths { return path.availableInterfaces.first { $0.type != .loopback }?.index }
    return nil
}

/// Real Bonjour, between two presences in this process.
@Suite(.serialized, .enabled("Bonjour doesn't work here", { await Loopback.works.value }))
struct BonjourPresenceTests {
    private let type = newServiceType()
    private let ada = recorder("ada")
    private let phone = recorder("Zoë’s iPhone 📱")
    /// Each look ends as soon as it has seen what it is for.
    private let patience: Duration = .seconds(120)

    private func presence(renewEvery: Duration = .seconds(60), staleAfter: TimeInterval = 180) -> BonjourPresence {
        BonjourPresence(service: type, renewEvery: renewEvery, staleAfter: staleAfter)
    }

    @Test func isFoundChangesAndIsGone() async {
        let (a, b) = (presence(), presence())
        var settled = ada
        settled.isSettled = true
        var lists: [[NearbyRecorder]] = []
        a.announce(ada, key: key)
        for await list in b.look(for: patience, me: phone.device.id, key: key) {
            lists.append(list)
            if list == [ada] { a.announce(settled, key: key) }
            if list == [settled] { a.stopAnnouncing() }
            if list.isEmpty { break }
        }
        #expect(lists == [[ada], [settled], []])
    }

    @Test func twoAtOnceSeeEachOther() async {
        let (a, b) = (presence(), presence())
        a.announce(ada, key: key)
        b.announce(phone, key: key)
        async let seenByA = first(of: a.look(for: patience, me: ada.device.id, key: key))
        async let seenByB = first(of: b.look(for: patience, me: phone.device.id, key: key))
        #expect(await seenByA == [phone])
        #expect(await seenByB == [ada])
    }

    @Test func anotherKeyIsIgnored() async {
        let (a, b, c) = (presence(), presence(), presence())
        a.announce(ada, key: otherKey)
        c.announce(phone, key: key)
        // By the time the one is found, the other has been seen as well.
        _ = await first(of: b.look(for: patience, me: UUID(), key: otherKey))
        #expect(await first(of: b.look(for: patience, me: UUID(), key: key)) == [phone])
        #expect(await first(of: b.look(for: .seconds(1), me: UUID(), key: key), where: { $0 != [phone] }) == nil)
    }

    /// Renewing keeps it from going stale, and the service stays the same one: no new name, which
    /// would take a second to be found again. The system holds back changes that follow each other
    /// fast, for up to 4 seconds here, and a busy machine can add more than that. So the renewed one
    /// may be stale for a moment too: what counts is that it is there once the other one has gone.
    @Test(.timeLimit(.minutes(4))) func isRenewedOnTheSameService() async throws {
        let (renewed, notRenewed) = (presence(renewEvery: .seconds(3)), presence())
        renewed.announce(ada, key: key)
        notRenewed.announce(phone, key: key)
        let (changes, change) = AsyncStream<Set<NWBrowser.Result.Change>>.makeStream()
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { change.yield($1) }
        browser.start(queue: ownQueue())
        var lists: [[NearbyRecorder]] = []
        for await list in presence(staleAfter: 8).look(for: patience, me: UUID(), key: key) {
            lists.append(list)
            if list == [ada], lists.contains(where: { $0.contains(phone) }) { break }
        }
        #expect(lists.contains { $0.contains(phone) })
        #expect(lists.last == [ada])
        var (names, removals, updates) = (Set<String>(), 0, 0)
        for await set in changes {
            for one in set {
                switch one {
                case .added(let result):
                    if case .service(let name, _, _, _) = result.endpoint { names.insert(name) }
                case .removed: removals += 1
                case .changed(_, _, let flags) where flags.contains(.metadataChanged): updates += 1
                default: break
                }
            }
            if names.count >= 2, updates >= 2 { break }
        }
        browser.cancel()
        change.finish()
        #expect(names.count == 2)
        #expect(removals == 0)
        #expect(updates >= 2)
        for name in names { #expect(!name.contains("ada") && !name.contains("iPhone")) }
        withExtendedLifetime((renewed, notRenewed)) {}
    }

    /// A phone that left the wifi during its recording: the system remembers what it announced there,
    /// under the same name as what it announces directly now.
    @Test(.enabled("Needs a network") { await networkInterface() != nil })
    func anOldOneOnAnotherInterfaceDoesNotHideANewOne() async throws {
        let network = try #require(await networkInterface())
        let sealingKey = Announcement.sealingKey(from: key)
        let old = try Announcement(recorder: ada, renewedAt: .now - 600).sealed(with: sealingKey)
        let new = try Announcement(recorder: ada, renewedAt: .now).sealed(with: sealingKey)
        let name = UUID().uuidString
        let remembered = ServiceOnInterface(name: name, type: type, record: old, interface: network)
        // Long enough to be found first, and it doesn't count.
        #expect(await first(of: presence().look(for: .seconds(3), me: UUID(), key: key)) == nil)
        let renewed = ServiceOnInterface(name: name, type: type, record: new, interface: Int(if_nametoindex("lo0")))
        #expect(await first(of: presence().look(for: patience, me: UUID(), key: key)) == [ada])
        withExtendedLifetime((remembered, renewed)) {}
    }

    @Test func aNewRecordingIsANewService() async {
        let (a, b) = (presence(), presence())
        let next = recorder("ada", id: ada.device.id, startedAt: ada.startedAt + 60)
        a.announce(ada, key: key)
        #expect(await first(of: b.look(for: patience, me: UUID(), key: key)) == [ada])
        a.stopAnnouncing()
        a.announce(next, key: key)
        #expect(await first(of: b.look(for: patience, me: UUID(), key: key), where: { $0 == [next] }) == [next])
    }

    @Test func isGoneWithItsOwner() async {
        let b = presence()
        var a: BonjourPresence? = presence()
        a?.announce(ada, key: key)
        var wasSeen = false
        for await list in b.look(for: patience, me: UUID(), key: key) {
            if list == [ada] { (wasSeen, a) = (true, nil) }
            if list.isEmpty { break }
        }
        #expect(wasSeen && a == nil)
        #expect(await first(of: b.look(for: .seconds(1), me: UUID(), key: key)) == nil)
    }

    @Test func thePermissionIsKnown() async {
        #expect(await presence().requestPermission() == true)
    }

    /// A type that Bonjour refuses makes both the listener and the browser fail.
    @Test func aFailureIsNotTheCallersProblem() async {
        let broken = BonjourPresence(service: "not a type")
        broken.announce(ada, key: key)
        #expect(await first(of: broken.look(for: .milliseconds(1500), me: UUID(), key: key)) == nil)
        broken.announce(phone, key: key)
        broken.stopAnnouncing()
    }
}
