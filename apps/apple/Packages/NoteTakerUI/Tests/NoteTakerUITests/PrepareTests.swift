import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Preparing a recording, meeting or import (Documents.swift, mockup 7): the sheet's context,
/// words and documents go to the recordings it starts; the calendar's event for every new
/// recording, a meeting or not, but not for an import.
@MainActor
struct PrepareTests {
    let docs = DocumentIntakeTests()
    var fix: FixTests { docs.fix }

    func model(
        llm: any LanguageModel = FakeLanguageModel(available: false), calendar: any CalendarSource = FakeCalendar(),
        space: DiskSpace = .system, capture: HeldCapture = HeldCapture()
    ) async -> AppModel {
        let models = ModelProvider(isDownloaded: { true }, load: { _ in DocumentIntakeTests.noPieces })
            .with(languageModel: llm)
        let input = AudioInput(
            permission: { .granted }, requestPermission: { true }, makeCapture: { capture },
            makeMeetingCapture: { MeetingCapture(microphone: capture, system: FakeAudioCapture(samples: [])) })
        let model = AppModel(
            store: docs.store, models: models, input: input, space: space, calendar: calendar, defaults: docs.defaults)
        await model.start()
        return model
    }

    func draft(_ model: AppModel) throws -> AppModel.PrepareDraft {
        guard case .draft(let draft) = model.prepare else { throw CancellationError() }
        return draft
    }

    func own(_ model: AppModel, _ id: UUID) -> Set<String> { docs.own(model, id) }

    func isInvitation(_ name: String?) -> Bool {
        name.map { $0.hasPrefix("Uitnodiging: ") || $0.hasPrefix("Invitation: ") } ?? false
    }

    /// An appointment going on now.
    static let meeting = CalendarEvent(
        title: "Stuurgroep Zuidrand", notes: "Overleg met Rijkswaterstaat over de planning.",
        attendees: ["Marieke van der Steen"], start: .now.addingTimeInterval(-300), end: .now.addingTimeInterval(3_000))

    @Test func aPreparedRecordingStartsWithItsWordsAndContext() async throws {
        let model = await model()
        let other = model.newContext(select: false)
        model.setLanguage(.en, of: other)
        model.addWord("Brinkhorst", to: .context(other))

        model.prepareRecording(meeting: false)
        let d = try draft(model)
        #expect(d.kind == .record && d.context == model.currentContext.id && d.words.isEmpty)
        model.setDraftContext(other)
        model.addWord("Wijnholds", alternatives: ["wijn holds"], to: .draft(d.id))
        #expect(model.words(of: .draft(d.id)).map(\.text) == ["Wijnholds"])
        // Nothing is saved for a draft.
        #expect(model.recordings.isEmpty)

        await model.startPrepared()
        let id = try #require(model.active?.id)
        let r = try #require(model.recording(id))
        #expect(r.contextId == other && r.spokenLanguage == .en)
        #expect(r.words?.map(\.text) == ["Wijnholds"] && r.words?.first?.alternatives == ["wijn holds"])
        #expect(docs.texts(r.applied) == ["Wijnholds", "Brinkhorst"])
        #expect(model.prepare == nil && model.pendingStart == nil)
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
    }

    @Test func wordsStillBeingFoundArriveDuringTheRecording() async throws {
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        llm.hold()
        let model = await model(llm: llm)
        model.prepareRecording(meeting: false)
        let d = try draft(model)
        model.addDocuments([try docs.write("agenda.txt", DocumentIntakeTests.agenda)], to: .draft(d.id))
        try await fix.waitUntil { llm.waiting > 0 }
        #expect(model.words(of: .draft(d.id)).contains { $0.text == "Rijkswaterstaat" })

        await model.startPrepared()
        let id = try #require(model.active?.id)
        // The words found so far came along; the document now gives its words to the recording.
        #expect(own(model, id).contains("Rijkswaterstaat"))
        #expect(model.documents.map(\.targets) == [[.recording(id)]])
        #expect(model.documentNames(of: .recording(id)).map(\.name) == ["agenda.txt"])

        llm.release()
        try await fix.waitUntil { own(model, id).contains("Schonauwen") }
        #expect(model.merged(for: try #require(model.recording(id))).contains { $0.text == "Schonauwen" })
        #expect(model.draft(d.id) == nil)
        await model.stopRecording()
    }

    @Test func aPreparedImportGivesEveryFileTheWords() async throws {
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        llm.hold()
        let model = await model(llm: llm)
        let first = try fix.wav()
        let second = fix.base.appendingPathComponent("Tweede.wav")
        try FileManager.default.copyItem(at: first, to: second)

        model.prepareImport([first, second])
        let d = try draft(model)
        #expect(d.kind == .importing([first, second]))
        model.addWord("Wijnholds", to: .draft(d.id))
        model.addDocuments([try docs.write("agenda.txt", DocumentIntakeTests.agenda)], to: .draft(d.id))
        try await fix.waitUntil { llm.waiting > 0 }

        await model.startPrepared()
        let ids = model.recordings.map(\.id)
        #expect(ids.count == 2)
        for id in ids {
            #expect(own(model, id).isSuperset(of: ["Wijnholds", "Rijkswaterstaat"]))
        }
        #expect(Set(model.documents.first?.targets ?? []) == Set(ids.map { .recording($0) }))

        llm.release()
        try await fix.waitUntil { ids.allSatisfy { own(model, $0).contains("Schonauwen") } }
        try await fix.waitUntil { ids.allSatisfy { model.recording($0)?.state == .ready } }
        try await docs.idle(model)
    }

    @Test func aMeetingWithTheCalendarOnGetsTheInvitationsWords() async throws {
        docs.defaults.set(true, forKey: "UseCalendar")
        let model = await model(calendar: FakeCalendar(events: [Self.meeting]))

        // Prepared: the invitation is the sheet's first document.
        model.prepareRecording(meeting: true)
        let d = try draft(model)
        let name = try #require(model.documents.first?.name)
        #expect(isInvitation(name) && name.hasSuffix("Stuurgroep Zuidrand"))
        // The agenda also says "Rijkswaterstaat", and the document read first gives a word its
        // source: add it once the invitation is read, or under load it can win.
        try await fix.waitUntil { model.document(named: name, for: .draft(d.id))?.state == .found }
        model.addDocuments([try docs.write("agenda.txt", DocumentIntakeTests.agenda)], to: .draft(d.id))
        try await fix.waitUntil { model.document(named: "agenda.txt", for: .draft(d.id))?.state == .found }
        #expect(model.documentNames(of: .draft(d.id)).first?.name == name)
        #expect(model.words(of: .draft(d.id)).contains { $0.text == "Rijkswaterstaat" && $0.source == name })
        model.cancelPrepared()
        #expect(model.documents.isEmpty)

        // At once: the words go on the meeting's own list.
        let id = try #require(await model.startRecording(meeting: true))
        try await fix.waitUntil { own(model, id).contains("Rijkswaterstaat") }
        #expect(isInvitation(model.recording(id)?.words?.first?.source))
        await model.stopRecording()
    }

    @Test func anOrdinaryRecordingWithTheCalendarOnGetsTheInvitationsWords() async throws {
        // A phone on the table at a meeting records it as an ordinary recording (ADR 0011).
        docs.defaults.set(true, forKey: "UseCalendar")
        let model = await model(calendar: FakeCalendar(events: [Self.meeting]))

        // Prepared: the sheet's first document.
        model.prepareRecording(meeting: false)
        let d = try draft(model)
        let name = try #require(model.documents.first?.name)
        #expect(isInvitation(name) && name.hasSuffix("Stuurgroep Zuidrand"))
        try await fix.waitUntil { model.document(named: name, for: .draft(d.id))?.state == .found }
        #expect(model.words(of: .draft(d.id)).contains { $0.text == "Rijkswaterstaat" && $0.source == name })
        await model.startPrepared()
        let prepared = try #require(model.active?.id)
        #expect(model.recording(prepared)?.source != .meeting)
        #expect(own(model, prepared).contains("Rijkswaterstaat"))
        await model.stopRecording()

        // At once.
        let id = try #require(await model.startRecording())
        try await fix.waitUntil { own(model, id).contains("Rijkswaterstaat") }
        #expect(isInvitation(model.recording(id)?.words?.first?.source))
        await model.stopRecording()
        try await docs.idle(model)
    }

    @Test func anImportDoesNotReadTheCalendar() async throws {
        // An import's sound was most likely recorded at another time than now.
        docs.defaults.set(true, forKey: "UseCalendar")
        let calendar = CountingCalendar(FakeCalendar(events: [Self.meeting]))
        let model = await model(calendar: calendar)
        model.prepareImport([try fix.wav()])
        #expect(model.documents.isEmpty)
        await model.startPrepared()
        _ = await model.importFiles([try fix.wav()])
        #expect(calendar.calls == 0 && model.documents.isEmpty)
        try await fix.waitUntil { model.recordings.allSatisfy { $0.state == .ready } }
        try await docs.idle(model)
    }

    @Test func theCalendarIsNotReadWhenItIsOff() async throws {
        let calendar = CountingCalendar(FakeCalendar(events: [Self.meeting]))
        let model = await model(calendar: calendar)
        for meeting in [true, false] {
            model.prepareRecording(meeting: meeting)
            model.cancelPrepared()
            _ = await model.startRecording(meeting: meeting)
            await model.stopRecording()
        }
        #expect(calendar.calls == 0)
        #expect(model.documents.isEmpty)
    }

    @Test func aPreparedStartThatFailsKeepsTheDraft() async throws {
        // No room at all: the start fails with a message.
        let model = await model(space: .fixed(1_000))
        model.prepareRecording(meeting: false)
        let d = try draft(model)
        model.addWord("Wijnholds", to: .draft(d.id))
        model.addDocuments([try docs.write("agenda.txt", DocumentIntakeTests.agenda)], to: .draft(d.id))
        await model.startPrepared()
        #expect(model.recordingError != nil && model.recordings.isEmpty && model.active == nil)
        #expect(model.prepare == nil && model.pendingStart?.id == d.id)
        #expect(model.documents.allSatisfy { $0.targets.contains(.draft(d.id)) } && !model.documents.isEmpty)
        // The message is closed: the sheet comes back with the words and documents.
        model.recordingError = nil
        model.messageClosed()
        let again = try draft(model)
        #expect(again.id == d.id && model.pendingStart == nil)
        #expect(model.words(of: .draft(d.id)).map(\.text).contains("Wijnholds"))
        #expect(!model.documents.isEmpty)
    }

    @Test func aLowSpaceAlertKeepsThePreparedStart() async throws {
        let model = await model(space: .fixed(300_000_000))
        let other = model.newContext(select: false)
        model.prepareRecording(meeting: false)
        let d = try draft(model)
        model.setDraftContext(other)
        model.addWord("Wijnholds", to: .draft(d.id))

        await model.startPrepared()
        #expect(model.lowSpaceWarning && model.recordings.isEmpty && model.active == nil)
        #expect(model.prepare == nil && model.pendingStart?.id == d.id)
        #expect(model.words(of: .draft(d.id)).map(\.text) == ["Wijnholds"])

        // "Toch opnemen".
        let id = try #require(await model.startRecording(meeting: model.lowSpaceForMeeting, anyway: true))
        #expect(model.recording(id)?.contextId == other)
        #expect(model.recording(id)?.words?.map(\.text) == ["Wijnholds"])
        #expect(model.pendingStart == nil)
        await model.stopRecording()

        // "Annuleren": the draft and its documents are dropped.
        model.lowSpaceWarning = false
        model.prepareRecording(meeting: false)
        let again = try draft(model)
        model.addDocuments([try docs.write("agenda.txt", DocumentIntakeTests.agenda)], to: .draft(again.id))
        await model.startPrepared()
        #expect(model.pendingStart?.id == again.id)
        model.cancelPendingStart()
        #expect(model.pendingStart == nil && model.documents.isEmpty)
    }
}

/// A calendar that counts every look at it.
final class CountingCalendar: CalendarSource, @unchecked Sendable {
    private let inner: FakeCalendar
    private let lock = NSLock()
    private var count = 0

    init(_ inner: FakeCalendar) { self.inner = inner }

    var calls: Int { lock.withLock { count } }
    private func counted() { lock.withLock { count += 1 } }

    var access: CalendarAccess {
        counted()
        return inner.access
    }

    func requestAccess() async -> Bool {
        counted()
        return await inner.requestAccess()
    }

    func currentEvent(at now: Date) -> CalendarEvent? {
        counted()
        return inner.currentEvent(at: now)
    }
}
