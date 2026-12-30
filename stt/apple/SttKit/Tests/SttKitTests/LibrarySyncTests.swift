import Foundation
import Testing
@testable import SttKit

/// A device with a library, as the app keeps it: shown at once, on disk when saved.
@MainActor
final class TestDevice: SyncedLibrary {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitSync-\(UUID().uuidString)")
    let store: RecordingStore
    let device: RecordingDevice
    private(set) var sync: LibrarySync!
    var canSync = true
    var isRecording = false
    var recordings: [Recording] = []
    var contexts: [RecordingContext] = []
    var editing: Set<UUID> = []
    var refusesToSave = false
    var whenAdded: (@MainActor () -> Void)?
    var whenSoundArrives: (@MainActor () -> Void)?
    private(set) var status = SyncStatus()
    private(set) var soundsArrived: [UUID] = []

    init(_ name: String, cloud: FakeCloud, contexts: [RecordingContext] = []) async throws {
        store = RecordingStore(baseDirectory: base)
        device = RecordingDevice(id: UUID(), name: name)
        self.contexts = contexts
        try await store.saveContexts(contexts)
        open(cloud)
    }

    /// Starts the app (again).
    func open(_ cloud: FakeCloud) {
        status = SyncStatus()
        sync = LibrarySync(store: store, transport: cloud, library: self, device: device.id, space: .fixed(100_000_000_000))
    }

    func restart(_ cloud: FakeCloud) async throws {
        recordings = await store.all()
        contexts = try await store.contexts(defaultName: "Algemeen")
        open(cloud)
    }

    func on() async throws {
        try await sync.setOn(true)
        await sync.run()
    }

    /// A finished recording of its own.
    @discardableResult
    func record(_ words: [String], title: String = "Overleg", in context: UUID) async throws -> UUID {
        var r = try await store.addRecording(title: title, context: context, device: device)
        try await store.saveTranscript(TranscriptMergeTests.transcript(words, speaker: 1), for: r.id)
        try AudioEncoder.encodeAAC(
            InMemoryAudio((0..<16_000).map { 0.2 * sin(Float($0) * 0.1) }), to: store.audioURL(for: r))
        r.state = .ready
        r.duration = 1
        r.wordCount = words.count
        r = try await store.save(r)
        recordings.insert(r, at: 0)
        return r.id
    }

    func edit(_ id: UUID, _ change: @Sendable (Transcript) -> Transcript) async throws {
        try await store.saveTranscript(change(try #require(try await store.transcript(for: id))), for: id)
        try await touch(id) { _ in }
    }

    func touch(_ id: UUID, _ change: @Sendable (inout Recording) -> Void) async throws {
        let r = try #require(try await store.update(id) {
            change(&$0)
            $0.edited()
        })
        recordings = recordings.map { $0.id == id ? r : $0 }
    }

    func setSync(_ on: Bool, of context: UUID) async throws {
        if on { try await sync.allow(context: context) }
        try await changeContexts { all in
            for i in all.indices where all[i].id == context { all[i].sync = on }
        }
    }

    func delete(_ id: UUID) async throws {
        recordings.removeAll { $0.id == id }
        let isPrivate = await store.stored(id).flatMap { LibrarySync.syncs($0, in: contexts) } == false
        try await store.delete(id, isPrivate: isPrivate)
    }

    func text(_ id: UUID) async throws -> String? {
        try await store.transcript(for: id)?.segments.flatMap(\.sentences).map(\.text).joined(separator: " ")
    }

    // MARK: SyncedLibrary

    func saved() async {}

    func changeContexts(_ change: @Sendable (inout [RecordingContext]) -> Void) async throws {
        change(&contexts)
        if refusesToSave { throw CocoaError(.fileWriteOutOfSpace) }
        try await store.saveContexts(contexts)
    }

    func changeRecording<Result: Sendable>(
        _ id: UUID, _ change: @Sendable (inout Recording, inout Transcript) -> Result
    ) async throws -> Result? {
        guard !editing.contains(id), let i = recordings.firstIndex(where: { $0.id == id }),
              var transcript = try await store.transcript(for: id) else { return nil }
        let result = change(&recordings[i], &transcript)
        if refusesToSave { throw CocoaError(.fileWriteOutOfSpace) }
        try await store.saveSynced(recordings[i], transcript: transcript)
        return result
    }

    func added(_ recording: Recording) {
        recordings.append(recording)
        whenAdded?()
    }

    func removeDeletedElsewhere(_ id: UUID) async throws -> Bool {
        if editing.contains(id) { return false }
        recordings.removeAll { $0.id == id }
        try await store.delete(id, elsewhere: true)
        return true
    }

    func soundArrived(for id: UUID) {
        soundsArrived.append(id)
        whenSoundArrives?()
    }
    private(set) var phases: [SyncStatus.Phase] = []
    func show(_ status: SyncStatus) {
        self.status = status
        phases.append(status.phase)
    }
}

@MainActor
struct LibrarySyncTests {
    let cloud = FakeCloud()
    let work = UUID()

    /// Two devices that both sync the context "Zuidrand", made on the first.
    func pair() async throws -> (TestDevice, TestDevice) {
        let mac = try await TestDevice(
            "ada", cloud: cloud, contexts: [RecordingContext(id: work, name: "Zuidrand", sync: true)])
        let phone = try await TestDevice(
            "iPhone", cloud: cloud, contexts: [RecordingContext(name: "Algemeen")])
        try await mac.on()
        try await phone.on()
        return (mac, phone)
    }

    /// Both sync until neither has anything left for the other.
    func both(_ a: TestDevice, _ b: TestDevice) async {
        for device in [a, b, a, b] { await device.sync.run() }
    }

    @Test func aRecordingArrivesWithTextAndSound() async throws {
        let (mac, phone) = try await pair()
        #expect(phone.contexts.map(\.name) == ["Algemeen", "Zuidrand"])
        let id = try await phone.record(["Goede", "morgen."], in: work)
        await phone.sync.run()
        #expect(phone.status.unsent.isEmpty)
        await mac.sync.run()

        let r = try #require(mac.recordings.first { $0.id == id })
        #expect(r.title == "Overleg" && r.state == .ready && r.device == phone.device && r.contextId == work)
        #expect(try await mac.text(id) == "Goede morgen.")
        #expect(mac.soundsArrived == [id])
        #expect(try Data(contentsOf: mac.store.audioURL(for: r)) == Data(contentsOf: phone.store.audioURL(for: r)))
        #expect(mac.status.awaitingSound.isEmpty)
        guard case .upToDate = mac.status.phase else { return #expect(Bool(false), "\(mac.status.phase)") }
        // Read back from disk it is the same, and nothing is sent again.
        try await mac.restart(cloud)
        let before = cloud.records(.recording).map(\.tag)
        await both(mac, phone)
        #expect(cloud.records(.recording).map(\.tag) == before)
        #expect(await mac.store.all().contains(r))
        // The searches make the 16 kHz sound from it.
        #expect(abs(try await mac.store.analysisAudio(for: r).duration - 1) < 0.2)
    }

    @Test func editsMadeApartAreMerged() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Met", "fluid", "audio."], in: work)
        await both(mac, phone)
        try await mac.edit(id) { transcriptEditWords(transcript: $0, first: 1, count: 2, text: "FluidAudio.") }
        try await phone.edit(id) { transcriptRenameSpeaker(transcript: $0, id: 1, name: "Anna") }
        try await phone.touch(id) { $0.title = "Stuurgroep" }
        await both(mac, phone)
        for device in [mac, phone] {
            #expect(try await device.text(id) == "Met FluidAudio.")
            #expect(try await device.store.transcript(for: id)?.speakers.first?.name == "Anna")
            #expect(device.recordings.first { $0.id == id }?.title == "Stuurgroep")
        }
        #expect(try await mac.store.transcript(for: id) == phone.store.transcript(for: id))
    }

    @Test func anotherDevicesSaveInBetweenIsMergedToo() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Dag", "Jan", "en", "Piet."], in: work)
        await both(mac, phone)
        try await mac.edit(id) { transcriptEditWords(transcript: $0, first: 1, count: 1, text: "Jaan") }
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 3, count: 1, text: "Pieter.") }
        // The phone saves after the Mac has fetched, right before the Mac saves.
        let once = Once()
        cloud.onSave { record in
            if record.id.kind == .recording, once.first() { await phone.sync.run() }
        }
        await mac.sync.run()
        cloud.onSave(nil)
        await both(mac, phone)
        #expect(try await mac.text(id) == "Dag Jaan en Pieter.")
        #expect(try await phone.text(id) == "Dag Jaan en Pieter.")
    }

    @Test func nothingLeavesWithoutThePersonsChoice() async throws {
        let (mac, phone) = try await pair()
        let algemeen = phone.contexts[0].id
        let own = try await phone.record(["Vertrouwelijk."], in: algemeen)
        let exception = try await phone.record(["Ook", "vertrouwelijk."], in: work)
        try await phone.touch(exception) { $0.sync = false }
        // Of a context that isn't here nobody knows whether it may leave.
        let unknown = try await phone.record(["Van", "wie?"], in: UUID())
        await both(phone, mac)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        #expect(cloud.records(.context).map(\.id.name) == [work.uuidString])
        #expect(mac.recordings.isEmpty && phone.recordings.map(\.id) == [unknown, exception, own])
        // A single recording of a private context, without that context's name.
        try await phone.touch(own) { $0.sync = true }
        await both(phone, mac)
        #expect(cloud.records(.recording).map(\.id.name) == [own.uuidString])
        #expect(mac.contexts.map(\.name) == ["Zuidrand"])
        #expect(mac.recordings.map(\.id) == [own])
    }

    @Test func aPrivateContextsWordsAndDocumentsStayHere() async throws {
        let (mac, phone) = try await pair()
        let place = mac.contexts.count
        try await mac.changeContexts {
            $0.append(RecordingContext(name: "Klant", terms: [WordListTerm(text: "Brinkhorst", source: "geheim.pdf")]))
        }
        let client = mac.contexts[place].id
        let id = try await mac.record(["Dag", "Brinkhost."], in: client)
        var transcript = try #require(try await mac.store.transcript(for: id))
        transcript.suggestions = [StoredSuggestion(
            id: 0, start: transcript.segments[0].sentences[0].words[1].start, oldText: "Brinkhost.", newText: "Brinkhorst.",
            kind: .wordList, source: SuggestionSource.document("geheim.pdf").label)]
        try await mac.store.saveTranscript(transcript, for: id)
        try await mac.touch(id) {
            $0.sync = true
            $0.applied = [WordListTerm(text: "Brinkhorst", source: "geheim.pdf")]
        }
        await both(mac, phone)
        let record = try #require(cloud.records(.recording).first)
        let sent = String(decoding: record.content + (try Data(contentsOf: #require(record.file))), as: UTF8.self)
        #expect(!sent.contains("geheim.pdf") && !sent.contains("Klant"))
        #expect(phone.recordings.map(\.id) == [id] && phone.recordings[0].applied == nil)
        // The Mac still knows where the word came from, and doesn't send that over and over.
        #expect(try await mac.store.transcript(for: id)?.suggestions[0].source == "document:geheim.pdf")
        let tag = record.tag
        await both(mac, phone)
        #expect(cloud.records(.recording).first?.tag == tag)
    }

    @Test func takenOutOfICloudItStaysOnTheOthersAndIsNotSentBack() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        // The phone has an edit that isn't sent when the Mac takes it out.
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        try await mac.touch(id) { $0.sync = false }
        await mac.sync.run()
        await both(phone, mac)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        #expect(try await phone.text(id) == "Goeie morgen.")
        #expect(phone.recordings.first?.sync == false)
        // Again on both: the versions are merged.
        try await mac.sync.allow(recording: id)
        try await mac.touch(id) { $0.sync = nil }
        try await mac.edit(id) { transcriptEditWords(transcript: $0, first: 1, count: 1, text: "avond.") }
        await both(mac, phone)
        #expect(try await phone.text(id) == "Goeie morgen.")
        try await phone.sync.allow(recording: id)
        try await phone.touch(id) { $0.sync = nil }
        await both(phone, mac)
        #expect(try await phone.text(id) == "Goeie avond.")
        #expect(try await mac.text(id) == "Goeie avond.")
        #expect(cloud.records(.sound).count == 1)
    }

    @Test func aContextTakenOutKeepsItsRecordingsHere() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await mac.setSync(false, of: work)
        await both(mac, phone)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.context).isEmpty && cloud.records(.sound).isEmpty)
        #expect(phone.contexts.first { $0.id == work }?.sync == false)
        #expect(phone.recordings.map(\.id) == [id] && phone.recordings[0].sync == nil)
        // On again on the phone: it goes along with its context there, and not on the Mac.
        try await phone.setSync(true, of: work)
        await both(phone, mac)
        #expect(cloud.records(.recording).count == 1 && cloud.records(.sound).count == 1)
        #expect(mac.contexts.first { $0.id == work }?.sync == false)
    }

    @Test func deletingGoesToTheOtherDeviceButNotOverAnEdit() async throws {
        let (mac, phone) = try await pair()
        let gone = try await mac.record(["Weg."], in: work)
        let edited = try await mac.record(["Blijft."], in: work)
        await both(mac, phone)
        try await phone.edit(edited) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Blijf.") }
        try await mac.delete(gone)
        try await mac.delete(edited)
        await mac.sync.run()
        #expect(cloud.records(.sound).isEmpty)
        await both(phone, mac)
        #expect(phone.recordings.map(\.id) == [edited] && mac.recordings.map(\.id) == [edited])
        #expect(try await mac.text(edited) == "Blijf.")
        #expect(cloud.records(.sound).map(\.id.name) == [edited.uuidString])
        #expect(await phone.store.all().map(\.id) == [edited])
    }

    @Test func anEditSentBeforeTheDeletionBeatsItToo() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Blijft."], in: work)
        await both(mac, phone)
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Blijf.") }
        await phone.sync.run()
        try await mac.delete(id)
        await both(mac, phone)
        #expect(mac.recordings.map(\.id) == [id] && phone.recordings.map(\.id) == [id])
        #expect(try await mac.text(id) == "Blijf.")
    }

    @Test func aFolderThatIsMissingIsNotADeletion() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try FileManager.default.removeItem(at: mac.store.folder(for: id))
        try await mac.restart(cloud)
        await both(mac, phone)
        #expect(phone.recordings.map(\.id) == [id] && cloud.records(.recording).first?.isDeleted == false)
    }

    @Test func aContextDeletedElsewhereStaysWhileSomethingIsLeftInIt() async throws {
        let (mac, phone) = try await pair()
        let shared = try await mac.record(["Gedeeld."], in: work)
        await both(mac, phone)
        let own = try await phone.record(["Alleen", "hier."], in: work)
        try await phone.touch(own) { $0.sync = false }
        try await mac.delete(shared)
        mac.contexts = [RecordingContext(name: "Algemeen")]
        try await mac.store.saveContexts(mac.contexts, deleted: [work])
        await both(mac, phone)
        #expect(phone.recordings.map(\.id) == [own])
        #expect(phone.contexts.first { $0.id == work }?.sync == false)
        #expect(mac.contexts.map(\.name) == ["Algemeen"])
        #expect(cloud.records(.context).map(\.isDeleted) == [true])
    }

    @Test func wordListsAreMergedPerWord() async throws {
        let (mac, phone) = try await pair()
        let kept = WordListTerm(text: "Zuidrand"), wrong = WordListTerm(text: "Fout")
        try await mac.changeContexts { $0[0].terms = [kept, wrong] }
        await both(mac, phone)
        try await mac.changeContexts { $0[0].terms.append(WordListTerm(text: "AERIUS")) }
        try await phone.changeContexts {
            $0[1].terms.removeAll { $0.text == "Fout" }
            $0[1].terms.append(WordListTerm(text: "Rijkswaterstaat"))
            $0[1].terms[0].alternatives = ["zuid rand"]
        }
        await both(mac, phone)
        #expect(Set(mac.contexts[0].terms.map(\.text)) == ["Zuidrand", "AERIUS", "Rijkswaterstaat"])
        #expect(mac.contexts[0].terms.first { $0.text == "Zuidrand" }?.alternatives == ["zuid rand"])
        #expect(mac.contexts[0].terms == phone.contexts[1].terms)
    }

    @Test func aContextMergedIntoAnotherIsThatOneEverywhere() async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: phone.contexts[0].id)
        let old = phone.contexts[0].id
        try await phone.changeContexts { all in
            let own = all.removeFirst()
            all[0].absorb(own)
        }
        await both(phone, mac)
        #expect(phone.contexts.map(\.id) == [work])
        #expect(mac.contexts.first { $0.id == work }?.aliases == [old])
        // The recording still names the old one on the phone.
        #expect(mac.recordings.map(\.id) == [id] && mac.recordings[0].contextId == work)
    }

    @Test func someoneEditingKeepsAChangeWaiting() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        mac.editing = [id]
        try await phone.edit(id) { transcriptRenameSpeaker(transcript: $0, id: 1, name: "Anna") }
        await phone.sync.run()
        await mac.sync.run()
        await mac.sync.run()
        #expect(try await mac.store.transcript(for: id)?.speakers.first?.name == nil)
        mac.editing = []
        try await mac.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        // Also after a restart it isn't forgotten.
        try await mac.restart(cloud)
        await both(mac, phone)
        for device in [mac, phone] {
            #expect(try await device.text(id) == "Goeie morgen.")
            #expect(try await device.store.transcript(for: id)?.speakers.first?.name == "Anna")
        }
    }

    @Test func whatCouldNotBeSavedIsFetchedAgain() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        await phone.sync.run()
        mac.refusesToSave = true
        await mac.sync.run()
        #expect(mac.status.phase == .failed)
        #expect(try await mac.text(id) == "Goede morgen.")
        // The app quits with the change only shown, and has room again.
        mac.refusesToSave = false
        try await mac.restart(cloud)
        await both(mac, phone)
        #expect(try await mac.text(id) == "Goeie morgen.")
        #expect(try await phone.text(id) == "Goeie morgen.")
    }

    @Test func deletedICloudDataTurnsSyncOffAndKeepsTheLibrary() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        cloud.deleteEverything()
        for device in [mac, phone] {
            await device.sync.run()
            #expect(device.status.phase == .off && device.status.stopped == .dataDeleted && device.status.key == nil)
            #expect(await device.store.all().map(\.id) == [id])
        }
        #expect(cloud.records(.recording).isEmpty)
        // On again on both: the same recording on both sides is one recording.
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        try await mac.on()
        try await phone.on()
        await both(mac, phone)
        #expect(try await mac.text(id) == "Goeie morgen.")
        #expect(cloud.records(.recording).count == 1)
        // The version that wasn't taken is still there.
        #expect(FileManager.default.fileExists(
            atPath: phone.store.folder(for: id).appendingPathComponent("transcript.other.json").path))
    }

    /// iCloud only finds the other device's cursor too old. What isn't sent again yet must not look
    /// like taken out by a person: that made whole libraries private.
    @Test func anotherDeviceStartingAnewTakesNothingOut() async throws {
        let (mac, phone) = try await pair()
        for word in ["Een.", "Twee.", "Drie."] { try await mac.record([word], in: work) }
        await both(mac, phone)
        cloud.deleteEverything()
        await mac.sync.run()
        #expect(mac.status.stopped == .dataDeleted)
        let sent = Countdown(1), cloud = cloud
        cloud.onSave { record in if record.id.kind == .recording, sent.over() { throw SyncError.offline } }
        try await mac.on()
        cloud.onSave(nil)
        #expect(cloud.records(.recording).count == 1)

        await phone.sync.run()
        #expect(phone.status.stopped == .dataDeleted && phone.status.phase == .off)
        #expect(phone.recordings.count == 3 && phone.recordings.allSatisfy { $0.sync == nil })
        #expect(phone.contexts.first { $0.id == work }?.sync == true)
        try await phone.on()
        await both(mac, phone)
        #expect(cloud.records(.recording).count == 3 && phone.recordings.count == 3 && mac.recordings.count == 3)
    }

    /// Nothing more goes to iCloud after the person deleted the data there, also not in the round
    /// that is going on.
    @Test(arguments: [SyncRecordID.Kind.recording, .sound]) func dataDeletedDuringARoundStopsIt(kind: SyncRecordID.Kind) async throws {
        let (mac, _) = try await pair()
        for word in ["Een.", "Twee.", "Drie."] { try await mac.record([word], in: work) }
        let second = Countdown(1), cloud = cloud
        cloud.onSave { record in if record.id.kind == kind, second.over() { cloud.deleteEverything() } }
        await mac.sync.run()
        cloud.onSave(nil)
        for kind in [SyncRecordID.Kind.recording, .context, .key, .sound] { #expect(cloud.records(kind).isEmpty) }
        #expect(mac.status.stopped == .dataDeleted && mac.status.phase == .off)
        #expect(mac.recordings.count == 3 && mac.recordings.allSatisfy { $0.sync == nil } && mac.contexts[0].sync == true)
    }

    /// What needs no room goes on: taking out, deleting and fetching. And a full iCloud isn't
    /// tried again and again.
    @Test func aFullICloudOnlyHoldsBackWhatIsSent() async throws {
        let (mac, phone) = try await pair()
        let secret = try await mac.record(["Een."], in: work), old = try await mac.record(["Twee."], in: work)
        await both(mac, phone)
        let theirs = try await phone.record(["Drie."], in: work)
        await phone.sync.run()
        let tried = Saves()
        cloud.onSave { record in
            guard !record.isDeleted else { return }
            tried.add(record.id.kind)
            throw SyncError.full
        }
        try await mac.changeContexts { $0[0].terms.append(WordListTerm(text: "Zuidrand")) }
        try await mac.record(["Vier."], in: work)
        try await mac.touch(secret) { $0.sync = false }
        await mac.sync.run()
        #expect(mac.status.phase == .full && mac.status.unsent.count == 1)
        #expect(!cloud.records(.recording).contains { $0.id.name == secret.uuidString })
        #expect(!cloud.records(.sound).contains { $0.id.name == secret.uuidString })
        #expect(mac.soundsArrived == [theirs])
        // Taking it out made room, so sending was tried once more.
        #expect(tried.all == [.context, .recording])
        for _ in 0..<3 { await mac.sync.run() }
        #expect(tried.all == [.context, .recording] && mac.status.phase == .full)
        // Deleting makes room as well.
        try await mac.delete(old)
        await mac.sync.run()
        #expect(cloud.records(.recording).first { $0.id.name == old.uuidString }?.isDeleted == true)
        #expect(tried.all == [.context, .recording, .context])
        cloud.onSave(nil)
        try await mac.sync.setOn(true)
        await both(mac, phone)
        #expect(mac.status.unsent.isEmpty && phone.recordings.count == 3 && !phone.recordings.contains { $0.id == old })
        #expect(phone.contexts.first { $0.id == work }?.terms.map(\.text) == ["Zuidrand"])
    }

    /// Even the mark of a deletion doesn't fit: then the sound makes room for it.
    @Test func deletingFromAFullICloudWorks() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await mac.delete(id)
        let cloud = cloud
        cloud.onSave { _ in if !cloud.records(.sound).isEmpty { throw SyncError.full } }
        await mac.sync.run()
        cloud.onSave(nil)
        #expect(cloud.records(.sound).isEmpty && cloud.records(.recording).map(\.isDeleted) == [true])
        await phone.sync.run()
        #expect(phone.recordings.isEmpty)
    }

    /// Not "up to date" while a word still waits: what a deletion made room for goes in that round.
    @Test func deletingMakesRoomForWhatWaited() async throws {
        let (mac, phone) = try await pair()
        let old = try await mac.record(["Een."], in: work)
        await both(mac, phone)
        let cloud = cloud
        cloud.onSave { record in if !record.isDeleted, !cloud.records(.sound).isEmpty { throw SyncError.full } }
        try await mac.changeContexts { $0[0].terms.append(WordListTerm(text: "Zuidrand")) }
        await mac.sync.run()
        #expect(mac.status.phase == .full)
        try await mac.delete(old)
        await mac.sync.run()
        cloud.onSave(nil)
        guard case .upToDate = mac.status.phase else { Issue.record("\(mac.status.phase)"); return }
        await phone.sync.run()
        #expect(phone.contexts.first { $0.id == work }?.terms.map(\.text) == ["Zuidrand"])
    }

    /// A context's end before that of one of its recordings would make the others keep that one.
    @Test func aFullICloudKeepsTheOrderOfDeletions() async throws {
        let (mac, phone) = try await pair()
        let ids = [try await mac.record(["Een."], in: work), try await mac.record(["Twee."], in: work)]
            .sorted { $0.uuidString < $1.uuidString }
        await both(mac, phone)
        for id in ids { try await mac.delete(id) }
        mac.contexts = [RecordingContext(name: "Algemeen")]
        try await mac.store.saveContexts(mac.contexts, deleted: [work])
        let log = Names(), cloud = cloud
        // The first doesn't fit until the second is gone.
        cloud.onSave { record in
            if record.id.name == ids[0].uuidString, cloud.records(.sound).contains(where: { $0.id.name == ids[1].uuidString }) {
                throw SyncError.full
            }
            if record.isDeleted { log.add(record.id.name) }
        }
        await mac.sync.run()
        cloud.onSave(nil)
        #expect(log.all == [ids[1], ids[0], work].map(\.uuidString))
        await phone.sync.run()
        #expect(phone.recordings.isEmpty && !phone.contexts.contains { $0.id == work })
    }

    /// The sound went first to make room, and then an edit elsewhere brought the recording back.
    @Test func aSoundRemovedTooSoonIsSentAgain() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        cloud.onSave { record in if record.isDeleted { throw SyncError.full } }
        try await phone.delete(id)
        await phone.sync.run()
        #expect(phone.status.phase == .full && cloud.records(.sound).isEmpty)
        try await mac.touch(id) { $0.title = "Kwartaaloverleg" }
        await mac.sync.run()
        #expect(cloud.records(.sound).count == 1)
        cloud.onSave(nil)
        await both(phone, mac)
        #expect(phone.recordings.map(\.title) == ["Kwartaaloverleg"] && phone.status.awaitingSound.isEmpty)
        #expect(cloud.records(.recording).map(\.isDeleted) == [false])
    }

    /// Deleted elsewhere while someone edits it here: its sound isn't sent again and again.
    @Test func aDeletedRecordingBeingEditedSendsNoSound() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await phone.delete(id)
        await phone.sync.run()
        mac.editing = [id]
        let sent = Saves()
        cloud.onSave { sent.add($0.id.kind) }
        for _ in 0..<3 { await mac.sync.run() }
        cloud.onSave(nil)
        #expect(sent.all.isEmpty && mac.recordings.map(\.id) == [id])
        mac.editing = []
        await mac.sync.run()
        #expect(mac.recordings.isEmpty)
    }

    /// Taking out what a person made private needs no room, so nothing else holds it back.
    @Test func aPrivateContextLeavesAFullICloud() async throws {
        let (mac, phone) = try await pair()
        let secret = UUID()
        try await mac.changeContexts { $0.append(RecordingContext(id: secret, name: "Geheim", sync: true)) }
        let id = try await mac.record(["Een."], in: work)
        await both(mac, phone)
        try await mac.delete(id)
        mac.contexts.removeAll { $0.id == secret }
        try await mac.store.saveContexts(mac.contexts, deleted: [secret], keptHere: [secret])
        cloud.onSave { _ in throw SyncError.full }
        await mac.sync.run()
        cloud.onSave(nil)
        #expect(mac.status.phase == .full && !cloud.records(.context).contains { $0.id.name == secret.uuidString })
    }

    /// What this device remembers of iCloud always belongs to a key it knows, also when its first
    /// round stops halfway: else it can't tell when all of it was deleted and begun anew.
    @Test func theKeyComesBeforeAnythingElse() async throws {
        let (mac, _) = try await pair()
        try await mac.record(["Een."], in: work)
        await mac.sync.run()
        let phone = try await TestDevice("iPad", cloud: cloud, contexts: [RecordingContext(name: "Algemeen")])
        var known: [Data?] = []
        phone.whenAdded = { known.append(phone.store.syncFolder.state()?.key) }
        try await phone.on()
        #expect(known == [cloud.records(.key).first?.content])
    }

    /// Off and on again while a sound is on its way: that round ends, and doesn't go on for hours
    /// while what became private stays in iCloud.
    @Test func offAndOnAgainStartsAnew() async throws {
        let (mac, _) = try await pair()
        let first = try await mac.record(["Een."], in: work)
        await mac.sync.run()
        for word in ["Twee.", "Drie.", "Vier."] { try await mac.record([word], in: work) }
        let log = Names(), once = Once(), cloud = cloud
        cloud.onSave { record in
            guard record.id.kind == .sound else { return }
            log.add(cloud.records(.recording).contains { $0.id.name == first.uuidString } ? "still there" : "taken out")
            guard once.first() else { return }
            try await mac.sync.setOn(false)
            try await mac.sync.setOn(true)
            try await mac.touch(first) { $0.sync = false }
            Task { await mac.sync.run() }
            while await !mac.sync.isWaitedFor { try await Task.sleep(for: .milliseconds(1)) }
        }
        await mac.sync.run()
        cloud.onSave(nil)
        // The first one is sent again if its round didn't get to noting it.
        #expect(log.all.first == "still there" && log.all.dropFirst().allSatisfy { $0 == "taken out" })
        #expect(mac.status.unsent.isEmpty && cloud.records(.sound).count == 3)
        #expect(!mac.phases.contains(.failed))
    }

    /// The sounds of a library can take hours: a change made meanwhile goes in between, and so does
    /// what a person takes out.
    @Test func aLongRoundMakesWay() async throws {
        let (mac, phone) = try await pair()
        let first = try await mac.record(["Een."], in: work)
        await mac.sync.run()
        for word in ["Twee.", "Drie.", "Vier."] { try await mac.record([word], in: work) }
        let log = Saves(), once = Once(), cloud = cloud
        cloud.onSave { record in
            log.add(record.id.kind)
            guard record.id.kind == .sound, once.first() else { return }
            #expect(cloud.records(.sound).count == 1)
            try await mac.touch(first) { $0.sync = false }
            try await mac.changeContexts { $0[0].terms.append(WordListTerm(text: "Zuidrand")) }
            Task { await mac.sync.run() }
            while await !mac.sync.isWaitedFor { try await Task.sleep(for: .milliseconds(1)) }
        }
        await mac.sync.run()
        cloud.onSave(nil)
        // Back only when everything is sent, also what another round did.
        #expect(log.all == [.recording, .recording, .recording, .sound, .context, .sound, .sound])
        #expect(mac.status.unsent.isEmpty && cloud.records(.sound).count == 3)
        #expect(!cloud.records(.recording).contains { $0.id.name == first.uuidString })
        await phone.sync.run()
        #expect(phone.recordings.count == 3 && phone.soundsArrived.count == 3)
    }

    @Test func turnedOffDuringARoundItStops() async throws {
        let (mac, phone) = try await pair()
        for word in ["Een.", "Twee.", "Drie."] { try await mac.record([word], in: work) }
        cloud.onSave { record in if record.id.kind == .recording { try? await mac.sync.setOn(false) } }
        await mac.sync.run()
        cloud.onSave(nil)
        #expect(cloud.records(.recording).count == 1 && cloud.records(.sound).isEmpty)
        // The switch doesn't jump back on for a moment either.
        let off = try #require(mac.phases.firstIndex(of: .off))
        #expect(mac.phases[off...].allSatisfy { $0 == .off })

        try await mac.on()
        let second = Countdown(1)
        cloud.onRecord { id in if id.kind == .sound, second.over() { try? await phone.sync.setOn(false) } }
        await phone.sync.run()
        cloud.onRecord(nil)
        // The one being fetched still comes in.
        #expect(phone.soundsArrived.count == 2 && phone.status.phase == .off)
        try await phone.on()
        #expect(phone.soundsArrived.count == 3)
    }

    @Test func anotherAccountGetsNothing() async throws {
        let (mac, _) = try await pair()
        try await mac.record(["Goede", "morgen."], in: work)
        cloud.signIn(as: "someone else")
        await mac.sync.run()
        #expect(mac.status.stopped == .otherAccount && cloud.records(.recording).isEmpty)
        #expect(mac.recordings.count == 1)
    }

    @Test func signedOutOrOfflineItGoesOnLater() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        cloud.fail(with: .signedOut)
        await mac.sync.run()
        #expect(mac.status.phase == .signedOut)
        cloud.fail(with: .busy(retryAfter: 60))
        await mac.sync.run()
        #expect(try #require(mac.status.retryAt) > .now)
        cloud.fail(with: .full)
        await mac.sync.run()
        #expect(mac.status.phase == .full)
        cloud.fail(with: nil)
        await both(mac, phone)
        #expect(phone.recordings.map(\.id) == [id])
    }

    @Test func fetchingEverythingAnewFindsWhatWasTakenOut() async throws {
        let (mac, phone) = try await pair()
        let taken = try await mac.record(["Een."], in: work), stays = try await mac.record(["Twee."], in: work)
        await both(mac, phone)
        try await mac.touch(taken) { $0.sync = false }
        await mac.sync.run()
        // The phone was away so long that iCloud no longer knows what it has seen, and it stops
        // halfway.
        var state = try #require(phone.store.syncFolder.state())
        state.cursors = [:]
        try phone.store.syncFolder.save(state)
        try await phone.restart(cloud)
        cloud.hand(over: 1)
        await both(phone, mac)
        #expect(phone.recordings.first { $0.id == taken }?.sync == false)
        #expect(phone.recordings.first { $0.id == stays }?.sync == nil)
        #expect(cloud.records(.recording).map(\.id.name) == [stays.uuidString])
    }

    @Test func aNewerAppsRecordIsLeftAlone() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        var record = try #require(cloud.records(.recording).first)
        record.schema = SyncRecord.schema + 1
        record.content = Data("something new".utf8)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: #require(record.file), to: copy)
        record.file = copy
        let tag = try await cloud.save(record)
        try await mac.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        await both(mac, phone)
        #expect(mac.status.needsUpdate && phone.status.needsUpdate)
        #expect(cloud.records(.recording).first?.tag == tag)
        #expect(try await mac.text(id) == "Goeie morgen.")
    }

    @Test func bothDevicesShareOneKey() async throws {
        let mac = try await TestDevice("ada", cloud: cloud, contexts: [RecordingContext(name: "Algemeen")])
        let phone = try await TestDevice("iPhone", cloud: cloud, contexts: [RecordingContext(name: "Algemeen")])
        cloud.respond(after: .milliseconds(5))
        async let one: Void = mac.on()
        async let two: Void = phone.on()
        _ = try await (one, two)
        #expect(mac.status.key?.count == 32 && mac.status.key == phone.status.key)
    }

    @Test func soundWaitsForARecording() async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: work)
        mac.isRecording = true
        await both(phone, mac)
        #expect(mac.recordings.map(\.id) == [id] && mac.soundsArrived.isEmpty)
        #expect(mac.status.awaitingSound == [id])
        mac.isRecording = false
        await mac.sync.run()
        #expect(mac.soundsArrived == [id] && mac.status.awaitingSound.isEmpty)
    }

    @Test func lettingItSyncAgainCountsAlsoRightAfterTakingItOut() async throws {
        let (mac, phone) = try await pair()
        let own = try await mac.record(["Goede", "morgen."], in: work)
        let moved = try await mac.record(["Goede", "avond."], in: work)
        try await mac.changeContexts { $0.append(RecordingContext(name: "Klant")) }
        let client = try #require(mac.contexts.last?.id)
        await both(mac, phone)
        try await mac.touch(own) { $0.sync = false }
        try await mac.touch(moved) { $0.contextId = client }
        await mac.sync.run()
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        // Before this device has fetched its own removal; a move asks nothing of the engine.
        try await mac.sync.allow(recording: own)
        try await mac.touch(own) { $0.sync = nil }
        try await mac.touch(moved) { $0.contextId = work }
        await mac.sync.run()
        await mac.sync.run()
        #expect(mac.recordings.map(\.sync) == [nil, nil])
        #expect(cloud.records(.recording).count == 2 && cloud.records(.sound).count == 2)
        // The same for a context.
        try await mac.setSync(false, of: work)
        await mac.sync.run()
        try await mac.setSync(true, of: work)
        await mac.sync.run()
        await mac.sync.run()
        #expect(mac.contexts.first { $0.id == work }?.sync == true)
        #expect(cloud.records(.context).count == 1 && cloud.records(.recording).count == 2)
    }

    @Test func aContextKeptHereDoesNotTakeOutWhatOthersMakeInIt() async throws {
        let (mac, phone) = try await pair()
        let moved = try await phone.record(["Verhuist."], in: work)
        try await phone.changeContexts { $0.append(RecordingContext(name: "Later", sync: true)) }
        let later = try #require(phone.contexts.last?.id)
        await both(phone, mac)
        try await mac.setSync(false, of: later)
        await both(mac, phone)
        try await phone.setSync(true, of: later)
        let new = try await phone.record(["Nieuw."], in: later)
        try await phone.touch(moved) { $0.contextId = later }
        await both(phone, mac)
        #expect(Set(cloud.records(.recording).map(\.id.name)) == [new.uuidString, moved.uuidString])
        #expect(phone.recordings.allSatisfy { $0.sync == nil })
        #expect(mac.recordings.map(\.id) == [moved] && mac.recordings[0].contextId == later)
        // Once a person lets it sync here, everything comes in.
        try await mac.setSync(true, of: later)
        await both(mac, phone)
        #expect(Set(mac.recordings.map(\.id)) == [new, moved] && mac.status.awaitingSound.isEmpty)
        #expect(cloud.records(.recording).count == 2)
    }

    @Test func aMergedEditIsNewToTheDeviceThatDeletes() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Dag", "Jan."], in: work)
        await both(mac, phone)
        // The phone's edit is the older one, and is only sent after the Mac's.
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Hoi") }
        try await mac.edit(id) { transcriptRenameSpeaker(transcript: $0, id: 1, name: "Anna") }
        let at = try #require(mac.recordings.first?.editedAt)
        let early = at.addingTimeInterval(-60)
        _ = try await phone.store.update(id) { $0.editedAt = early }
        phone.recordings[0].editedAt = early
        await mac.sync.run()
        await phone.sync.run()
        try await mac.delete(id)
        await both(mac, phone)
        #expect(try await phone.text(id) == "Hoi Jan.")
        #expect(try await mac.text(id) == "Hoi Jan.")
    }

    @Test func deletingWhatWasKeptHereLeavesTheOthersTheirs() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        // Private and deleted before a round took it out, and with an edit elsewhere.
        try await phone.edit(id) { transcriptEditWords(transcript: $0, first: 0, count: 1, text: "Goeie") }
        await phone.sync.run()
        try await mac.touch(id) { $0.sync = false }
        try await mac.delete(id)
        await both(mac, phone)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        #expect(mac.recordings.isEmpty && phone.recordings.map(\.id) == [id])
        #expect(try await phone.text(id) == "Goeie morgen.")
        // A context the same way.
        try await mac.setSync(false, of: work)
        mac.contexts = [RecordingContext(name: "Algemeen")]
        try await mac.store.saveContexts(mac.contexts, deleted: [work], keptHere: [work])
        await both(mac, phone)
        #expect(cloud.records(.context).isEmpty)
        #expect(phone.contexts.contains { $0.id == work && $0.sync == false })
    }

    @Test func aContextKeptHereSurvivesItsDeletionElsewhere() async throws {
        let (mac, phone) = try await pair()
        try await mac.changeContexts { $0[0].terms = [WordListTerm(text: "Zuidrand")] }
        await both(mac, phone)
        try await mac.setSync(false, of: work)
        // Not the only one, which would stay anyway.
        try await mac.changeContexts { $0.append(RecordingContext(name: "Klant")) }
        phone.contexts.removeAll { $0.id == work }
        try await phone.store.saveContexts(phone.contexts, deleted: [work])
        await both(phone, mac)
        #expect(mac.contexts.first?.id == work && mac.contexts[0].terms.count == 1)
        // And it can go to the others again.
        try await mac.setSync(true, of: work)
        await both(mac, phone)
        #expect(mac.contexts.first?.id == work && mac.contexts[0].terms.count == 1)
        #expect(phone.contexts.first { $0.id == work }?.terms.count == 1)
    }

    /// iCloud has the version, but the answer never came: no base says so.
    @Test func aSaveWithoutAnAnswerIsStillThisDevicesOwn() async throws {
        let (mac, phone) = try await pair()
        let kept = try await mac.record(["Vertrouwelijk."], in: work)
        let deleted = try await mac.record(["Weg."], in: work)
        try await mac.touch(deleted) { $0.title = "Weg ermee" }
        await mac.sync.run()
        for id in [kept, deleted] { mac.store.syncFolder.removeBase(of: id) }
        try await mac.restart(cloud)
        var state = try #require(mac.store.syncFolder.state())
        state.cursors = [:]
        try mac.store.syncFolder.save(state)
        mac.open(cloud)
        try await mac.touch(kept) { $0.sync = false }
        try await mac.delete(deleted)
        await mac.sync.run()
        await both(phone, mac)
        #expect(cloud.records(.recording).filter { !$0.isDeleted }.isEmpty && cloud.records(.sound).isEmpty)
        #expect(mac.recordings.map(\.id) == [kept] && phone.recordings.isEmpty)
    }

    /// The person makes it private, or deletes it, on the other device while the sound goes up.
    @Test(arguments: [true, false]) func aSoundOnItsWayDoesNotStayBehind(deletes: Bool) async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: work)
        let once = Once()
        cloud.onSave { record in
            guard record.id.kind == .sound, once.first() else { return }
            await mac.sync.run()
            if deletes { try await mac.delete(id) } else { try await mac.touch(id) { $0.sync = false } }
            await mac.sync.run()
        }
        await phone.sync.run()
        cloud.onSave(nil)
        #expect(cloud.records(.sound).isEmpty)
        await both(phone, mac)
        #expect(cloud.records(.sound).isEmpty && cloud.records(.recording).filter { !$0.isDeleted }.isEmpty)
        #expect(phone.recordings.map(\.id) == (deletes ? [] : [id]))
    }

    @Test func aSoundLeftBehindGoesOnceTheRemovalIsHeardOf() async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: work)
        let once = Once(), cloud = cloud
        cloud.onSave { record in
            guard record.id.kind == .sound, once.first() else { return }
            await mac.sync.run()
            try await mac.touch(id) { $0.sync = false }
            await mac.sync.run()
            // The sound still arrives, and then the connection is gone.
            cloud.fail(with: .offline)
        }
        await phone.sync.run()
        cloud.onSave(nil)
        cloud.fail(with: nil)
        #expect(cloud.records(.sound).count == 1)
        await phone.sync.run()
        #expect(cloud.records(.sound).isEmpty && cloud.records(.recording).isEmpty)
    }

    @Test func aDeletionCutOffHalfwayTakesTheSoundToo() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await mac.delete(id)
        // Its record is emptied, and then the connection is gone: the note is still there.
        let tag = try #require(mac.store.syncFolder.bases()[id]?.tag)
        _ = try await cloud.save(SyncRecord(id: SyncRecordID(.recording, id), isDeleted: true, tag: tag))
        await mac.sync.run()
        #expect(cloud.records(.sound).isEmpty && mac.store.syncFolder.deletions().isEmpty)
    }

    @Test func aRecordingTakenInWithoutItsBaseStillGetsItsSound() async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: work)
        await phone.sync.run()
        let before = try #require(mac.store.syncFolder.state())
        mac.isRecording = true
        await mac.sync.run()
        // The app ended right after the recording was put in the library.
        mac.store.syncFolder.removeBase(of: id)
        try mac.store.syncFolder.save(before)
        mac.isRecording = false
        try await mac.restart(cloud)
        await mac.sync.run()
        #expect(mac.soundsArrived == [id] && mac.status.unsent.isEmpty)
        // Or the disk was full right after: the folder is there, and the library doesn't know it.
        mac.store.syncFolder.removeBase(of: id)
        try mac.store.syncFolder.save(before)
        mac.recordings = []
        mac.open(cloud)
        await mac.sync.run()
        #expect(mac.recordings.map(\.id) == [id])
        guard case .upToDate = mac.status.phase else { return #expect(Bool(false), "\(mac.status.phase)") }
    }

    @Test func aRecordingThatBeginsStopsTheSoundsComingIn() async throws {
        let (mac, phone) = try await pair()
        for i in 0..<3 { try await phone.record(["Nummer", "\(i)."], in: work) }
        await phone.sync.run()
        mac.whenSoundArrives = { mac.isRecording = true }
        await mac.sync.run()
        #expect(mac.soundsArrived.count == 1 && mac.recordings.count == 3)
        mac.whenSoundArrives = nil
        mac.isRecording = false
        await mac.sync.run()
        #expect(mac.soundsArrived.count == 3)
    }

    @Test func aDocumentOfAnEarlierPrivateContextIsNotNamed() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Dag", "Brinkhost."], in: work)
        var transcript = try #require(try await mac.store.transcript(for: id))
        transcript.suggestions = [StoredSuggestion(
            id: 0, start: transcript.segments[0].sentences[0].words[1].start, oldText: "Brinkhost.", newText: "Brinkhorst.",
            kind: .wordList, source: SuggestionSource.document("geheim.pdf").label)]
        try await mac.store.saveTranscript(transcript, for: id)
        await both(mac, phone)
        #expect(try await phone.store.transcript(for: id)?.suggestions.map(\.source) == [nil])
        // With the document on the context's own list it may be named, when something is sent.
        try await mac.changeContexts { $0[0].terms = [WordListTerm(text: "Brinkhorst", source: "geheim.pdf")] }
        try await mac.touch(id) { $0.title = "Stuurgroep" }
        await both(mac, phone)
        #expect(try await phone.store.transcript(for: id)?.suggestions.map(\.source) == ["document:geheim.pdf"])
    }

    @Test func whatTheScreenShowsAsPrivateIsNotSent() async throws {
        let (mac, _) = try await pair()
        let id = try await mac.record(["Vertrouwelijk."], in: work)
        // The choice is shown, but could not be saved.
        mac.recordings[0].sync = false
        await mac.sync.run()
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        #expect(await mac.store.stored(id)?.sync == nil)
    }

    @Test func whatIsInICloudIsKnownAlsoWhileSyncIsOff() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        #expect(mac.status.copies == [id, work])
        try await mac.sync.setOn(false)
        #expect(mac.status.copies == [id, work] && mac.status.phase == .off)
        try await mac.restart(cloud)
        await mac.sync.run()
        #expect(mac.status.copies == [id, work])
    }

    @Test func aRecordingKeptHereSurvivesItsDeletionElsewhereAlsoWhenItSyncsAgain() async throws {
        let (mac, phone) = try await pair()
        let id = try await phone.record(["Goede", "morgen."], in: work)
        await both(phone, mac)
        try await phone.delete(id)
        try await mac.setSync(false, of: work)
        await both(phone, mac)
        #expect(mac.recordings.map(\.id) == [id])
        // The context's switch, which is no edit of the recording.
        try await mac.setSync(true, of: work)
        await mac.sync.run()
        #expect(mac.recordings.map(\.id) == [id])
        try await phone.setSync(true, of: work)
        await both(phone, mac)
        #expect(mac.recordings.map(\.id) == [id] && phone.recordings.map(\.id) == [id])
        #expect(try await mac.text(id) == "Goede morgen.")
        #expect(cloud.records(.sound).count == 1)
    }

    @Test func aContextsRecordingsAreDeletedBeforeIt() async throws {
        let (mac, phone) = try await pair()
        for i in 0..<3 { try await mac.record(["Nummer", "\(i)."], in: work) }
        await both(mac, phone)
        // The phone looks in between each two.
        cloud.onSave { record in if record.isDeleted { await phone.sync.run() } }
        for id in mac.recordings.map(\.id) { try await mac.delete(id) }
        mac.contexts = [RecordingContext(name: "Algemeen")]
        try await mac.store.saveContexts(mac.contexts, deleted: [work])
        await mac.sync.run()
        cloud.onSave(nil)
        await both(phone, mac)
        #expect(phone.recordings.isEmpty && !phone.contexts.contains { $0.id == work })
    }

    @Test func deletingAPrivateCopyLeavesWhatAnotherDeviceSyncsNow() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await mac.setSync(false, of: work)
        await both(mac, phone)
        try await phone.setSync(true, of: work)
        await phone.sync.run()
        #expect(cloud.records(.recording).count == 1)
        // The Mac hasn't seen that yet.
        try await mac.delete(id)
        mac.contexts = [RecordingContext(name: "Algemeen")]
        try await mac.store.saveContexts(mac.contexts, deleted: [work], keptHere: [work])
        await both(mac, phone)
        #expect(cloud.records(.recording).count == 1 && cloud.records(.sound).count == 1 && cloud.records(.context).count == 1)
        #expect(phone.contexts.first { $0.id == work }?.sync == true && phone.recordings[0].sync == nil)
        #expect(!mac.contexts.contains { $0.id == work } && mac.store.syncFolder.deletions().isEmpty)
    }

    @Test func anEditTakenBackDoesNotBeatADeletion() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        try await phone.touch(id) { $0.title = "Anders" }
        try await phone.touch(id) { $0.title = "Overleg" }
        await phone.sync.run()
        try await mac.delete(id)
        await both(mac, phone)
        #expect(mac.recordings.isEmpty && phone.recordings.isEmpty)
        // But one made after that does.
        let other = try await mac.record(["Goede", "avond."], in: work)
        await both(mac, phone)
        try await phone.touch(other) { $0.title = "Anders" }
        try await phone.touch(other) { $0.title = "Overleg" }
        await phone.sync.run()
        try await phone.touch(other) { $0.title = "Stuurgroep" }
        try await mac.delete(other)
        await both(mac, phone)
        #expect(mac.recordings.map(\.title) == ["Stuurgroep"] && phone.recordings.count == 1)
    }

    @Test func aContextIsOnDiskBeforeItIsSent() async throws {
        let (mac, phone) = try await pair()
        await both(mac, phone)
        // The words are shown, but could not be saved.
        mac.contexts[0].terms = [WordListTerm(text: "Zuidrand")]
        await mac.sync.run()
        try await mac.restart(cloud)
        await both(mac, phone)
        #expect(mac.contexts[0].terms.count == 1 && phone.contexts.first { $0.id == work }?.terms.count == 1)
        // Still no room: nothing is sent.
        mac.contexts[0].terms.append(WordListTerm(text: "AERIUS"))
        mac.refusesToSave = true
        let tag = cloud.records(.context).first?.tag
        await mac.sync.run()
        #expect(mac.status.phase == .failed && cloud.records(.context).first?.tag == tag)
    }

    @Test func aSoundIsSentAgainAfterItsRecordingWasPrivateHere() async throws {
        let (mac, phone) = try await pair()
        let id = try await mac.record(["Goede", "morgen."], in: work)
        try await phone.changeContexts { $0.append(RecordingContext(name: "Later", sync: true)) }
        let later = try #require(phone.contexts.last?.id)
        await both(mac, phone)
        await both(mac, phone)
        try await mac.setSync(false, of: later)
        await both(mac, phone)
        try await phone.setSync(true, of: later)
        try await phone.touch(id) { $0.contextId = later }
        await both(phone, mac)
        #expect(mac.recordings.first?.contextId == later)
        try await phone.setSync(false, of: later)
        await both(phone, mac)
        #expect(cloud.records(.sound).isEmpty && cloud.records(.recording).isEmpty)
        try await mac.setSync(true, of: later)
        await mac.sync.run()
        #expect(cloud.records(.recording).count == 1 && cloud.records(.sound).count == 1)
    }

    @Test func aTextThatCannotBeReadDoesNotStopTheRest() async throws {
        let (mac, phone) = try await pair()
        let broken = try await mac.record(["Goede", "morgen."], in: work), fine = try await mac.record(["Dag."], in: work)
        await both(mac, phone)
        let file = mac.store.folder(for: broken).appendingPathComponent("transcript.json")
        let whole = try Data(contentsOf: file)
        try Data("{".utf8).write(to: file)
        mac.editing = [broken] // The app can't change it either.
        try await phone.touch(broken) { $0.title = "Een" }
        try await phone.touch(fine) { $0.title = "Twee" }
        await both(phone, mac)
        #expect(mac.recordings.first { $0.id == fine }?.title == "Twee")
        guard case .upToDate = mac.status.phase else { return #expect(Bool(false), "\(mac.status.phase)") }
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        // Put back, the change comes in.
        try whole.write(to: file)
        mac.editing = []
        await mac.sync.run()
        #expect(mac.recordings.first { $0.id == broken }?.title == "Een")
    }

    @Test func aContextLostHereComesBack() async throws {
        let (mac, phone) = try await pair()
        try await mac.changeContexts { $0[0].terms = [WordListTerm(text: "Zuidrand")] }
        let id = try await mac.record(["Goede", "morgen."], in: work)
        await both(mac, phone)
        // contexts.json was damaged, and began anew.
        try await mac.changeContexts { $0 = [RecordingContext(name: "Algemeen")] }
        try await mac.touch(id) { $0.title = "Stuurgroep" }
        await both(mac, phone)
        #expect(mac.contexts.first { $0.id == work }?.terms.map(\.text) == ["Zuidrand"])
        #expect(phone.recordings.first?.title == "Stuurgroep")
    }

    /// Whatever two devices do, in any order and with rounds cut off anywhere, they end up the
    /// same, and nothing private leaves.
    @Test(arguments: 0..<12) func randomEditsEndUpTheSame(seed: UInt64) async throws {
        var random = SplitMix(seed: seed)
        let (mac, phone) = try await pair()
        let devices = [mac, phone]
        cloud.hand(over: 2)
        let secret = try await mac.record(["Geheim."], in: work)
        try await mac.touch(secret) { $0.sync = false }
        for _ in 0..<3 { try await mac.record((0..<12).map { "woord\($0)" }, in: work) }
        await both(mac, phone)
        for step in 0..<30 {
            let device = devices[Int.random(in: 0..<2, using: &random)]
            guard let id = device.recordings.filter({ $0.id != secret }).randomElement(using: &random)?.id else { break }
            let place = UInt32.random(in: 0..<10, using: &random)
            switch Int.random(in: 0..<8, using: &random) {
            case 0, 1:
                try await device.edit(id) { transcriptEditWords(transcript: $0, first: place, count: 1, text: "stap\(step)") }
            case 2: try await device.touch(id) { $0.title = "Titel \(step)" }
            case 3: try await device.edit(id) { transcriptRenameSpeaker(transcript: $0, id: 1, name: "Naam \(step)") }
            case 4:
                let i = try #require(device.contexts.firstIndex { $0.id == work })
                try await device.changeContexts { $0[i].terms.append(WordListTerm(text: "term\(step)")) }
            case 5:
                // A round that fails somewhere.
                let saves = Countdown(Int.random(in: 0..<3, using: &random))
                cloud.onSave { _ in if saves.over() { throw SyncError.offline } }
                await device.sync.run()
                cloud.onSave(nil)
            case 6: try await device.restart(cloud)
            default: await device.sync.run()
            }
        }
        await both(mac, phone)
        await both(mac, phone)
        #expect(Set(mac.recordings.map(\.id)).subtracting([secret]) == Set(phone.recordings.map(\.id)))
        for r in phone.recordings {
            #expect(try await mac.store.transcript(for: r.id) == phone.store.transcript(for: r.id))
            #expect(mac.recordings.first { $0.id == r.id }?.title == r.title)
        }
        let lists = devices.map { d in Set(d.contexts.first { $0.id == work }!.terms.map(\.text)) }
        #expect(lists[0] == lists[1])
        #expect(!cloud.records(.recording).contains { $0.id.name == secret.uuidString })
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

final class Names: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    var all: [String] { lock.withLock { names } }
    func add(_ name: String) { lock.withLock { names.append(name) } }
}

/// What was sent, in order.
final class Saves: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [SyncRecordID.Kind] = []
    var all: [SyncRecordID.Kind] { lock.withLock { kinds } }
    func add(_ kind: SyncRecordID.Kind) { lock.withLock { kinds.append(kind) } }
}

final class Countdown: @unchecked Sendable {
    private let lock = NSLock()
    private var left: Int
    init(_ n: Int) { left = n }
    func over() -> Bool { lock.withLock { defer { left -= 1 }; return left <= 0 } }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
