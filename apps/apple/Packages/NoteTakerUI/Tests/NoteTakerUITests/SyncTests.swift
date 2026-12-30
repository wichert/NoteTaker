import Foundation
import Observation
import os
@testable import SttKit
import Testing
@testable import NoteTakerUI

/// Two apps of one person on one fake iCloud (ADR 0012).
@MainActor
struct SyncTests {
    let cloud = FakeCloud()
    let air = FakeAirspace()
    /// Six seconds of silence and tone.
    static let sound: [Float] = (0..<96_000).map { (i: Int) -> Float in
        (i / 16_000) % 2 == 1 ? 0.3 * sin(Float(i) * 0.18) : 0
    }

    func app(
        _ name: String, base: URL? = nil, speed: Double = 1_000, suggestions: Bool = true, byItself: Bool = false
    ) async throws -> AppModel {
        let base = base ?? FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUISync-\(UUID().uuidString)")
        let model = AppModel(
            store: RecordingStore(baseDirectory: base), models: .fake, input: .fake(Self.sound, speed: speed),
            space: .fixed(100_000_000_000), defaults: UserDefaults(suiteName: "NoteTakerUISync-\(UUID().uuidString)")!,
            transport: cloud, presence: air.presence(), deviceName: name)
        model.showsSuggestions = suggestions
        // Never over by itself: a test says so (`settles`), or a busy machine decides what happens.
        model.firstLook = .seconds(3_600)
        model.wholeLook = .seconds(3_600)
        // Only when a test says so: which device sends first may decide what comes out.
        model.syncAfterChange = byItself ? .milliseconds(20) : .seconds(3_600)
        model.syncEvery = byItself ? .milliseconds(100) : .seconds(3_600)
        await model.start()
        return model
    }

    /// Both on, with the Mac's first context synced and merged with the phone's.
    func pair(byItself: Bool = false) async throws -> (mac: AppModel, phone: AppModel) {
        let mac = try await app("ada", byItself: byItself)
        let phone = try await app("Wichert's iPhone", suggestions: false, byItself: byItself)
        await mac.setSync(on: true)
        await mac.setSync(true, ofContext: mac.contexts[0].id)
        await mac.syncNow()
        await phone.setSync(on: true)
        phone.mergeContexts(try #require(phone.sameContext))
        await both(phone, mac)
        return (mac, phone)
    }

    func both(_ a: AppModel, _ b: AppModel) async {
        for model in [a, b, a, b] { await model.syncNow() }
    }

    /// `recorder` records and is past its first look, as one that began long ago.
    func settles(_ recorder: AppModel) async throws -> UUID {
        recorder.firstLook = .zero
        let id = try #require(await recorder.startRecording())
        try await waitUntil("settled") { isSettled(recorder) }
        return id
    }

    func isSettled(_ model: AppModel) -> Bool {
        air.announced.contains { $0.device.id == model.device?.id && $0.isSettled }
    }

    /// Both record, each past its first look before they can see each other: found too late.
    func bothSettle(_ mac: AppModel, _ phone: AppModel) async throws -> (mac: UUID, phone: UUID) {
        air.permission = false
        let there = try await settles(phone), here = try await settles(mac)
        return (here, there)
    }

    func waitUntil(_ what: Comment? = nil, _ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition(), what)
    }

    func record(on model: AppModel) async throws -> UUID {
        let id = try #require(await model.startRecording())
        try await waitUntil { (model.active?.status.duration ?? 0) > 5 }
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
        return id
    }

    @Test func aRecordingOfThePhoneIsReadAndSearchedOnTheMac() async throws {
        let (mac, phone) = try await pair()
        #expect(phone.contexts.map(\.id) == mac.contexts.map(\.id) && phone.sameContext == nil)
        let id = try await record(on: phone)
        await phone.syncNow()
        #expect(phone.syncStatus.unsent.isEmpty)
        await mac.syncNow()
        let there = try #require(phone.recording(id)), here = try #require(mac.recording(id))
        #expect(here.title == there.title && here.device?.name == "Wichert's iPhone" && here.recorded?.count == 1)
        #expect(await mac.transcript(for: id) == phone.transcript(for: id))
        #expect(mac.missingSound.isEmpty)
        // The phone doesn't look for suggestions; the Mac does, and says so to every device.
        try await waitUntil { mac.recording(id)?.suggested == true && mac.suggestionQueue.isEmpty }
        await both(mac, phone)
        #expect(phone.recording(id)?.suggested == true)
        #expect(mac.saveError == nil && phone.saveError == nil)
    }

    @Test func undoTakesBackOnlyItsOwnChange() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        let undo = UndoManager()
        undo.groupsByEvent = false
        let before = try #require(await mac.transcript(for: id))
        let speaker = before.segments[0].sentences[0].speaker ?? 0
        undo.beginUndoGrouping()
        await mac.applyFix(id, edit: Edit(first: 0, count: 1, text: "Zuidrand", wrong: "x", right: "Zuidrand"), undo: undo)
        undo.endUndoGrouping()
        let fixed = try #require(await mac.transcript(for: id))
        #expect(fixed != before)
        // Meanwhile the phone names the speaker.
        _ = await phone.transcript(for: id)
        await phone.renameSpeaker(id, speaker: speaker, to: "Anna")
        await both(phone, mac)
        #expect(mac.transcripts[id].map { AppModel.speakerName(speaker, in: $0) } == "Anna")
        undo.undo()
        let undone = try #require(mac.transcripts[id])
        #expect(undone.segments == before.segments && AppModel.speakerName(speaker, in: undone) == "Anna")
        undo.redo()
        #expect(mac.transcripts[id]?.segments == fixed.segments)
        #expect(mac.transcripts[id].map { AppModel.speakerName(speaker, in: $0) } == "Anna")
        await both(mac, phone)
        #expect(await phone.transcript(for: id) == mac.transcripts[id])
    }

    @Test func aChoiceMadeDuringTheRecordingHolds() async throws {
        let (mac, _) = try await pair()
        let id = try #require(await mac.startRecording())
        await mac.setSync(false, ofRecording: id)
        mac.rename(id, to: "Functioneringsgesprek")
        await mac.stopRecording()
        await mac.syncNow()
        let r = try #require(mac.recording(id))
        #expect(r.state == .ready && r.sync == false && r.title == "Functioneringsgesprek" && r.editedAt != nil)
        #expect(await mac.store.all().first == r)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        // Its words don't go on the synced context's list by themselves.
        #expect(mac.lastRemember == .context && mac.firstRemember(for: id) == .recording)
        await mac.applyFix(
            id, edit: Edit(first: 0, count: 1, text: "Zuidrand", wrong: "x", right: "Zuidrand"),
            remember: mac.firstRemember(for: id))
        #expect(mac.contexts[0].terms.isEmpty && mac.lastRemember == .context)
    }

    @Test func aChangeWaitsWhileSomeoneIsEditing() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        mac.beginEditing(id)
        phone.rename(id, to: "Stuurgroep")
        await both(phone, mac)
        #expect(mac.recording(id)?.title != "Stuurgroep")
        await phone.delete(id)
        await both(phone, mac)
        #expect(mac.recording(id) != nil)
        mac.endEditing(id)
        await both(mac, phone)
        #expect(mac.recordings.isEmpty && phone.recordings.isEmpty)
    }

    @Test func recordingIsRefusedWhileAnotherDeviceRecords() async throws {
        let (mac, phone) = try await pair()
        let first = try await settles(phone)
        let refused = await mac.startRecording()
        try await waitUntil { mac.active == nil && mac.otherRecorder != nil }
        #expect(mac.otherRecorder == "Wichert's iPhone")
        #expect(refused.flatMap { mac.recording($0) } == nil && mac.recordings.isEmpty)
        #expect(await mac.store.all().isEmpty)
        #expect(phone.active?.id == first && phone.active?.alsoRecording == nil)
        // Once the phone has stopped, the Mac may.
        await phone.stopRecording()
        mac.otherRecorder = nil
        let id = try #require(await mac.startRecording())
        try await Task.sleep(for: .milliseconds(500))
        #expect(mac.active?.id == id && mac.otherRecorder == nil)
        await mac.stopRecording()
    }

    @Test func ofTwoStartsAtOnceOneGoesOn() async throws {
        let (mac, phone) = try await pair()
        let now = Date.now
        for model in [mac, phone] { model.clock = { now } }
        async let one = mac.startRecording()
        async let two = phone.startRecording()
        _ = await (one, two)
        try await waitUntil { mac.otherRecorder != nil || phone.otherRecorder != nil }
        try await Task.sleep(for: .milliseconds(500))
        let recording = [mac, phone].filter { $0.active != nil }
        #expect(recording.count == 1)
        let lower = [mac, phone].min { $0.device!.id.uuidString < $1.device!.id.uuidString }
        #expect(recording.first === lower)
        for model in recording { await model.stopRecording() }
    }

    @Test func whoGoesOnOfTwoRecorders() {
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }, now = Date.now
        func other(_ id: UUID, began: Double, settled: Bool = false) -> NearbyRecorder {
            NearbyRecorder(device: RecordingDevice(id: id, name: "x"), startedAt: now + began, isSettled: settled)
        }
        // Together: exactly one of the two goes on, also when their clocks differ a little.
        for difference in [-3.0, 0, 3] {
            #expect(other(ids[0], began: difference).goesOn(asSeenFrom: now, by: ids[1]))
            #expect(!other(ids[1], began: difference).goesOn(asSeenFrom: now, by: ids[0]))
        }
        // It has been recording for a while, also when that it is settled isn't known here yet.
        #expect(other(ids[1], began: -10).goesOn(asSeenFrom: now, by: ids[0]))
        #expect(other(ids[1], began: 0, settled: true).goesOn(asSeenFrom: now, by: ids[0]))
    }

    @Test func aRefusedPreparedRecordingKeepsItsWords() async throws {
        let (mac, phone) = try await pair()
        _ = try await settles(phone)
        mac.prepareRecording(meeting: false)
        guard case .draft(let draft)? = mac.prepare else { return #expect(Bool(false), "no sheet") }
        mac.addWords([WordListTerm(text: "Zuidrand")], to: .draft(draft.id))
        await mac.startPrepared()
        try await waitUntil { mac.otherRecorder != nil && mac.active == nil }
        #expect(mac.prepare == nil && mac.recordings.isEmpty)
        // The message is closed: the sheet is back.
        mac.otherRecorder = nil
        mac.messageClosed()
        guard case .draft(let again)? = mac.prepare else { return #expect(Bool(false), "no sheet") }
        #expect(again.words.map(\.text) == ["Zuidrand"] && again.context == draft.context)
        await phone.stopRecording()
    }

    @Test func whatIsInICloudIsNotTakenOutWithoutAQuestion() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        mac.choose(private: true, forContext: mac.contexts[0].id)
        #expect(mac.confirmPrivate == .context(mac.contexts[0].id) && mac.contexts[0].sync == true)
        mac.choose(false, forRecording: id)
        #expect(mac.confirmPrivate == .recording(id, false) && mac.recording(id)?.sync == nil)
        await mac.makePrivate(.recording(id, false))
        await both(mac, phone)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        // The phone keeps its copy, on that device only.
        #expect(phone.recording(id)?.sync == false && !phone.inCloud(phone.recording(id)!))
        // Letting it sync again needs no question.
        mac.choose(nil, forRecording: id)
        try await waitUntil { mac.recording(id)?.sync == nil }
        #expect(mac.confirmPrivate == .recording(id, false) || mac.confirmPrivate == nil)
    }

    @Test func foundTooLateBothGoOn() async throws {
        let (mac, phone) = try await pair()
        let id = try await bothSettle(mac, phone).mac
        air.permission = true
        try await waitUntil { mac.active?.alsoRecording == "Wichert's iPhone" }
        #expect(mac.active?.id == id && mac.otherRecorder == nil)
        await mac.stopRecording()
        await phone.stopRecording()
        #expect(mac.recordings.count == 1 && phone.recordings.count == 1)
    }

    @Test func aContinuedRecordingThatIsRefusedStaysInterrupted() async throws {
        let (mac, phone) = try await pair()
        let left = try await mac.store.addRecording(title: "Afgebroken", context: mac.contexts[0].id, device: mac.device)
        mac.recordings.insert(left, at: 0)
        _ = try await settles(phone)
        await mac.continueRecording(left.id)
        try await waitUntil { mac.otherRecorder != nil && mac.active == nil }
        #expect(mac.recording(left.id).map(mac.isInterrupted) == true)
        #expect(mac.recording(left.id)?.recorded?.last?.end != nil)
        await phone.stopRecording()
    }

    @Test func recordingsOfTheSameMomentPointToEachOther() async throws {
        let model = try await app("ada")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func add(_ title: String, _ device: RecordingDevice, _ parts: [(Double, Double)]) async throws {
            var r = try await model.store.addRecording(title: title, device: device)
            r.state = .ready
            r.recorded = parts.map { RecordedStretch(start: start + $0.0, end: start + $0.1) }
            model.recordings.append(r)
        }
        let ada = RecordingDevice(id: UUID(), name: "ada"), phone = RecordingDevice(id: UUID(), name: "iPhone")
        try await add("Mac", ada, [(0, 600), (1200, 1800)])
        try await add("iPhone, zelfde", phone, [(100, 700)])
        try await add("iPhone, in de pauze", phone, [(620, 1190)])
        try await add("Mac, zelfde", ada, [(0, 600)])
        #expect(model.recordedAtTheSameTime(as: model.recordings[0]).map(\.title) == ["iPhone, zelfde"])
        #expect(model.recordedAtTheSameTime(as: model.recordings[2]).isEmpty)
    }

    @Test func contextsWithOneNameAreAskedAbout() async throws {
        let mac = try await app("ada"), phone = try await app("iPhone")
        await mac.setSync(on: true)
        await phone.setSync(on: true)
        // Both let theirs sync before they saw the other's.
        await mac.setSync(true, ofContext: mac.contexts[0].id)
        await phone.setSync(true, ofContext: phone.contexts[0].id)
        await both(mac, phone)
        let onMac = try #require(mac.sameContext), onPhone = try #require(phone.sameContext)
        #expect(onMac.here.id == mac.contexts[0].id && onPhone.here.id == phone.contexts[0].id)
        // Both say they are one, at the same time.
        mac.mergeContexts(onMac)
        phone.mergeContexts(onPhone)
        await both(mac, phone)
        #expect(mac.contexts.count == 1 && mac.contexts.map(\.id) == phone.contexts.map(\.id))
        #expect(mac.sameContext == nil && phone.sameContext == nil)
        #expect(mac.contexts[0].sync == true)
    }

    @Test func contextsCanBeKeptApart() async throws {
        let mac = try await app("ada"), phone = try await app("iPhone")
        await mac.setSync(on: true)
        let name = mac.contexts[0].name
        await mac.setSync(true, ofContext: mac.contexts[0].id)
        await mac.syncNow()
        await phone.setSync(on: true)
        phone.keepContextsApart(try #require(phone.sameContext))
        await both(phone, mac)
        #expect(phone.contexts.map(\.name) == ["\(name) (iPhone)", name])
        #expect(phone.sameContext == nil && mac.contexts.map(\.name) == [name])
    }

    @Test func aRestartGoesOnWhereItWas() async throws {
        let (mac, phone) = try await pair()
        let base = mac.store.root.deletingLastPathComponent()
        let id = try await record(on: mac)
        await mac.saved()
        let again = try await app("ada", base: base)
        #expect(again.device == mac.device)
        try await waitUntil { cloud.records(.recording).count == 1 && cloud.records(.sound).count == 1 }
        await phone.syncNow()
        #expect(phone.recording(id) != nil)
    }

    /// A folder that can't be written to, for as long as `body` runs.
    func unwritable(_ folder: URL, _ body: () async -> Void) async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        await body()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    @Test func aChangeThatCouldNotBeSavedIsSavedTheNextTime() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        let before = try #require(await mac.transcript(for: id))
        let speaker = before.segments[0].sentences[0].speaker ?? 0
        _ = await phone.transcript(for: id)
        await phone.renameSpeaker(id, speaker: speaker, to: "Anna")
        await phone.syncNow()
        try await unwritable(mac.store.folder(for: id)) { await mac.syncNow() }
        #expect(mac.syncStatus.phase == .failed)
        #expect(try await mac.store.transcript(for: id) == before)
        // The app didn't restart, so it may show the change already.
        await both(mac, phone)
        for model in [mac, phone] {
            let stored = try #require(try await model.store.transcript(for: id))
            #expect(AppModel.speakerName(speaker, in: stored) == "Anna")
        }
        // The same for the contexts.
        phone.renameContext(phone.contexts[0].id, to: "Zuidrand")
        await phone.syncNow()
        try await unwritable(mac.store.root.deletingLastPathComponent()) { await mac.syncNow() }
        await both(mac, phone)
        #expect(mac.contexts.map(\.name) == ["Zuidrand"] && phone.contexts.map(\.name) == ["Zuidrand"])
        #expect(try await mac.store.contexts(defaultName: "x").map(\.name) == ["Zuidrand"])
    }

    @Test func movingOutOfICloudIsAskedFirst() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac), work = mac.contexts[0].id
        await both(mac, phone)
        let client = mac.newContext(named: "Klant", select: false)
        let undo = UndoManager()
        undo.groupsByEvent = false
        mac.moveRecording(id, to: client, undo: undo)
        #expect(mac.confirmPrivate == .move(id, to: client) && mac.recording(id)?.contextId == work)
        undo.beginUndoGrouping()
        await mac.makePrivate(.move(id, to: client))
        undo.endUndoGrouping()
        mac.confirmPrivate = nil
        try await waitUntil { mac.recording(id)?.contextId == client }
        await both(mac, phone)
        #expect(cloud.records(.recording).isEmpty && cloud.records(.sound).isEmpty)
        #expect(phone.recording(id)?.sync == false)
        // Undone at once it syncs again, and that needs no question.
        undo.undo()
        try await waitUntil { mac.recording(id)?.contextId == work }
        await both(mac, phone)
        #expect(mac.recording(id)?.sync == nil && mac.confirmPrivate == nil)
        #expect(cloud.records(.recording).count == 1 && cloud.records(.sound).count == 1)
        // While it isn't in iCloud, nothing is asked.
        let own = mac.newContext(named: "Eigen", select: false)
        let other = try #require(await mac.startRecording(context: client))
        await mac.stopRecording()
        mac.moveRecording(other, to: own)
        #expect(mac.confirmPrivate == nil && mac.recording(other)?.contextId == own)
    }

    @Test(arguments: [true, false], [true, false])
    func aSpeakerChosenInAnOlderTextIsStillThatOne(names: Bool, phoneFirst: Bool) async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        // Both give one word to someone new, who gets the same number on both.
        let start = try #require(await phone.transcript(for: id)), last = UInt32(words(start).count - 1)
        await phone.giveWords(id, first: 0, count: 1, to: nil)
        await mac.giveWords(id, first: last, count: 1, to: nil)
        // The menu is open on the phone, with the text of now.
        let seen = try #require(phone.transcripts[id]), chosen = try #require(speakers(seen).first ?? nil)
        #expect(mac.transcripts[id].map(speakers)?.last == chosen)
        if phoneFirst { await both(phone, mac) } else { await both(mac, phone) }
        // Whoever sends first keeps the number: else it is the Mac's person now.
        #expect((phone.transcripts[id].map(speakers)?.last == chosen) != phoneFirst)
        if names {
            await phone.renameSpeaker(id, speaker: chosen, to: "Anna", seen: seen)
        } else {
            await phone.giveWords(id, first: 1, count: 1, to: chosen, seen: seen)
        }
        let now = try #require(phone.transcripts[id]), of = speakers(now)
        #expect(words(now) == words(start) && of.first != of.last)
        if names {
            #expect(now.speakers.first { $0.id == of[0] }?.name == "Anna")
            #expect(now.speakers.filter { $0.name != nil }.count == 1)
        } else {
            #expect(of[1] == of[0])
        }
    }

    private func words(_ t: Transcript) -> [String] { t.segments.flatMap(\.sentences).flatMap(\.words).map(\.text) }
    private func speakers(_ t: Transcript) -> [UInt32?] {
        t.segments.flatMap(\.sentences).flatMap { sentence in sentence.words.map { _ in sentence.speaker } }
    }

    @Test func deletingSaysWhatItDoesElsewhere() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await both(mac, phone)
        let r = try #require(mac.recording(id))
        #expect(mac.reachOfDeleting(r) == .everywhere && mac.reachOfDeleting(mac.contexts[0]) == .everywhere)
        #expect(!mac.staysHere)
        // With sync off, the copy is still in iCloud: nothing says otherwise.
        await mac.setSync(on: false)
        #expect(mac.reachOfDeleting(r) == .everywhereLater && !mac.staysHere)
        #expect(mac.reachOfDeleting(mac.contexts[0]) == .everywhereLater)
        mac.choose(private: true, forContext: mac.contexts[0].id)
        #expect(mac.confirmPrivate == .context(mac.contexts[0].id))
        mac.confirmPrivate = nil
        // One kept here is deleted only here.
        await mac.setSync(on: true)
        await mac.setSync(false, ofRecording: id)
        #expect(mac.reachOfDeleting(try #require(mac.recording(id))) == .onlyHere)
        await mac.delete(id)
        await both(mac, phone)
        #expect(cloud.records(.recording).isEmpty && phone.recording(id)?.sync == false)
    }

    @Test func aRefusalIsWaitedForByWhoQuits() async throws {
        let (mac, phone) = try await pair()
        air.permission = false
        _ = try await settles(phone)
        _ = await mac.startRecording()
        air.permission = true
        // Right when it is being refused. The end is only for a refusal that never comes.
        let end = ContinuousClock.now + .seconds(500)
        while mac.active?.isStopping == false, .now < end { await Task.yield() }
        #expect(mac.active?.isStopping == true)
        await mac.stopRecording()
        #expect(mac.active == nil && mac.recordings.isEmpty)
        #expect(await mac.store.all().isEmpty)
        await phone.stopRecording()
    }

    @Test func theOtherRecorderIsNoLongerNamedOnceItStopped() async throws {
        let (mac, phone) = try await pair()
        _ = try await bothSettle(mac, phone)
        air.permission = true
        try await waitUntil { mac.active?.alsoRecording != nil }
        await phone.stopRecording()
        try await waitUntil("gone") { mac.active?.alsoRecording == nil }
        #expect(mac.active != nil)
        await mac.stopRecording()
    }

    @Test func wordsForAMergedContextGoToTheOneItIsNow() async throws {
        let model = try await app("ada")
        let old = model.contexts[0].id
        let new = model.newContext(named: "Zuidrand", select: false)
        var all = model.contexts
        let gone = try #require(all.firstIndex { $0.id == old })
        let merged = all.remove(at: gone)
        all[0].absorb(merged)
        model.setContexts(all)
        model.addWords([WordListTerm(text: "Brinkhorst")], to: .context(old))
        #expect(model.context(new)?.terms.map(\.text) == ["Brinkhorst"])
    }

    @Test func aMissingSoundIsSeenWhoeverMadeTheRecording() async throws {
        let model = try await app("ada")
        let id = try await record(on: model)
        #expect(!model.lacksSound(try #require(model.recording(id))))
        try FileManager.default.removeItem(at: model.audioURL(for: try #require(model.recording(id))))
        #expect(model.lacksSound(try #require(model.recording(id))))
    }

    @Test func deletingSaysOnlyWhatIsTrue() async throws {
        let (mac, phone) = try await pair()
        // Never sent: iCloud is full.
        cloud.fail(with: .full)
        let unsent = try await record(on: mac)
        await mac.syncNow()
        #expect(mac.reachOfDeleting(try #require(mac.recording(unsent))) == .onlyHere)
        cloud.fail(with: nil)
        await both(mac, phone)
        #expect(mac.reachOfDeleting(try #require(mac.recording(unsent))) == .everywhere)
        // Of a context that isn't here, but in iCloud all the same.
        mac.recordings[0].contextId = UUID()
        #expect(mac.reachOfDeleting(mac.recordings[0]) == .everywhere)
        await mac.delete(unsent)
        await both(mac, phone)
        #expect(phone.recordings.isEmpty)
    }

    @Test func inAnotherAccountNotEverythingStaysHere() async throws {
        let (mac, _) = try await pair()
        cloud.signIn(as: "someone else")
        await mac.syncNow()
        #expect(mac.syncStatus.stopped == .otherAccount && !mac.staysHere)
    }

    @Test func aMoveTakenBackIsAskedFirstToo() async throws {
        let (mac, phone) = try await pair()
        let work = mac.contexts[0].id, client = mac.newContext(named: "Klant", select: false)
        let id = try #require(await mac.startRecording(context: client))
        await mac.stopRecording()
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        mac.moveRecording(id, to: work, undo: undo)
        undo.endUndoGrouping()
        try await waitUntil { mac.recording(id)?.contextId == work }
        await both(mac, phone)
        #expect(cloud.records(.recording).count == 1)
        undo.undo()
        #expect(mac.confirmPrivate == .move(id, to: client) && mac.recording(id)?.contextId == work)
    }

    @Test func theOtherRecorderIsFollowedAfterTheLook() async throws {
        let (mac, phone) = try await pair()
        _ = try await bothSettle(mac, phone)
        // After a pause it looks again, now for a short time.
        mac.wholeLook = .milliseconds(300)
        mac.pauseRecording()
        air.permission = true
        mac.resumeRecording()
        try await waitUntil { mac.active?.alsoRecording != nil }
        try await Task.sleep(for: .seconds(1))
        #expect(mac.active?.alsoRecording == "Wichert's iPhone")
        await phone.stopRecording()
        try await waitUntil("gone") { mac.active?.alsoRecording == nil }
        await mac.stopRecording()
    }

    /// iOS keeps the app going for as long as the last job lasts, also to send what it made. All
    /// the sounds of a library can take hours: a new import doesn't wait for them.
    @Test func anImportDoesNotWaitForWhatIsBeingSent() async throws {
        let (_, phone) = try await pair()
        let work = FakeBackgroundWork()
        phone.backgroundWork = work
        // The first sound to be sent takes until the second import is done.
        let (gate, open) = AsyncStream<Void>.makeStream()
        cloud.onSave { record in
            if record.id.kind == .sound { for await _ in gate {} }
        }
        let first = try #require(await phone.importFiles([try wav()]).first)
        try await waitUntil { phone.recording(first)?.state == .ready }
        try await Task.sleep(for: .milliseconds(300))
        #expect(work.jobs.first?.ended == false)
        let second = try #require(await phone.importFiles([try wav()]).first)
        try await waitUntil("second") { phone.recording(second)?.state == .ready }
        open.finish()
        cloud.onSave(nil)
        try await waitUntil { work.jobs.allSatisfy { $0.ended } }
        await phone.syncNow()
        #expect(cloud.records(.sound).count == 2)
    }

    private func wav() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try AudioEncoder.encodeAAC(InMemoryAudio(Self.sound), to: url)
        return url
    }

    /// What is changed here is sent, and looked for there, without anyone asking for it.
    @Test func changesTravelByThemselves() async throws {
        let (mac, phone) = try await pair(byItself: true)
        let id = try await record(on: mac)
        try await waitUntil { phone.recording(id) != nil && !phone.missingSound.contains(id) }
        mac.rename(id, to: "Overleg")
        try await waitUntil { phone.recording(id)?.title == "Overleg" }
        await mac.renameSpeaker(id, speaker: 1, to: "Anna")
        try await waitUntil { phone.transcripts[id]?.speakers.contains { $0.name == "Anna" } == true }
        mac.renameContext(mac.contexts[0].id, to: "Zuidrand")
        try await waitUntil { phone.contexts.map(\.name) == ["Zuidrand"] }
    }

    /// Sending a library can take hours: meanwhile what others change comes in every few minutes.
    @Test func aLongUploadLetsTheOthersIn() async throws {
        let (mac, phone) = try await pair()
        let context = mac.contexts[0].id
        await mac.setSync(false, ofContext: context)
        await mac.syncNow()
        for _ in 0..<3 { _ = try await record(on: mac) }
        // From here on by itself, as when the app starts with all of that still to be sent.
        await mac.setSync(true, ofContext: context)
        mac.syncEvery = .milliseconds(50)
        let titles = OSAllocatedUnfairLock(initialState: [String]())
        cloud.onSave { record in
            guard record.id.kind == .sound else { return }
            let title = await phone.contexts[0].name
            let seen = await mac.contexts[0].name
            titles.withLock { $0.append("\(seen) \(title)") }
            await phone.renameContext(phone.contexts[0].id, to: title + "+")
            await phone.syncNow()
            for _ in 0..<6_000 {
                if await mac.sync?.isWaitedFor == true { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("nothing asks for another round")
        }
        mac.startSync()
        try await waitUntil { titles.withLock(\.count) == 3 && mac.syncStatus.unsent.isEmpty }
        cloud.onSave(nil)
        mac.inUse(false)
        // Each sound finds what the phone did during the one before.
        #expect(titles.withLock { $0 }.allSatisfy { $0.split(separator: " ")[0] == $0.split(separator: " ")[1] })
    }

    /// A view drawn again closes a menu that is open in it, so a round in which nothing happens
    /// must not touch what the pages and menus read.
    @Test(.timeLimit(.minutes(10))) func aNoticeFromICloudFetchesWhatChanged() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        await mac.syncNow()
        #expect(phone.recording(id) == nil)
        #expect(await phone.changesArrived(within: .seconds(3_600)))
        #expect(phone.recording(id) != nil)
        // iOS wants an answer in half a minute, however slow iCloud is; the fetch goes on.
        mac.rename(id, to: "Kwartaaloverleg")
        await mac.syncNow()
        // Every round asks for the key first: iCloud answers once the test has looked.
        let (gate, open) = AsyncStream<Void>.makeStream()
        cloud.onRecord { id in if id == .key { for await _ in gate {} } }
        #expect(await phone.changesArrived(within: .zero))
        #expect(phone.recording(id)?.title != "Kwartaaloverleg")
        open.finish()
        try await waitUntil { phone.recording(id)?.title == "Kwartaaloverleg" }
        cloud.onRecord(nil)
        await phone.setSync(on: false)
        #expect(await phone.changesArrived() == false)
        // Only for iCloud itself, and only while sync is on.
        #expect(!mac.wantsPushes)
    }

    @Test func aQuietRoundDrawsNothingAgain() async throws {
        let (mac, phone) = try await pair()
        let id = try await record(on: mac)
        try await waitUntil { mac.suggestionQueue.isEmpty && mac.suggesting == nil }
        await both(mac, phone)
        let r = try #require(mac.recording(id)), context = mac.contexts[0]
        let drawn = Once()
        withObservationTracking {
            _ = (mac.inCloud(r), mac.inCloud(context), mac.staysHere, mac.sameContext == nil)
            _ = (mac.reachOfDeleting(r), mac.reachOfDeleting(context), mac.syncOutline, mac.missingSound)
            _ = (mac.recordings, mac.contexts, mac.transcripts)
        } onChange: { _ = drawn.first() }
        let before = mac.syncStatus
        await mac.syncNow()
        #expect(mac.syncStatus != before && drawn.first())
    }

    @Test func withoutATransportNothingIsThere() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUISync-\(UUID().uuidString)")
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: .fake(Self.sound, speed: 1_000))
        await model.start()
        #expect(!model.offersSync)
        await model.setSync(on: true)
        #expect(!model.syncStatus.isOn)
        let id = try await record(on: model)
        await model.delete(id)
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("Sync").path))
    }
}

/// True the first time it is asked.
private final class Once: Sendable {
    private let done = OSAllocatedUnfairLock(initialState: false)
    func first() -> Bool { done.withLock { was in defer { was = true }; return !was } }
}
