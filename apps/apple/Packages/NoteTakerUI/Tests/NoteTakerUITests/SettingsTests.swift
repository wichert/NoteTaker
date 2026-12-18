import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Settings (mockup 12: the calendar, off until turned on, with the Mac's permission) and the
/// Archief menu's "Woorden…" and "Stukken toevoegen…" (mockup 13). The menus and keys themselves
/// are checked in the built app: SwiftUI commands can't be tested here.
@MainActor
struct SettingsTests {
    let prepare = PrepareTests()
    var docs: DocumentIntakeTests { prepare.docs }
    var fix: FixTests { prepare.fix }

    func model(calendar: any CalendarSource = FakeCalendar(), capture: HeldCapture = HeldCapture()) async -> AppModel {
        await prepare.model(calendar: calendar, capture: capture)
    }

    @Test func theCalendarIsOffByDefault() async {
        let calendar = FakeCalendar(events: [PrepareTests.meeting], access: .notDetermined)
        let model = await model(calendar: calendar)
        #expect(!model.useCalendar && !model.calendarDenied)
        #expect(docs.defaults.object(forKey: "UseCalendar") == nil)
        model.checkCalendarAccess()
        #expect(!model.useCalendar && calendar.requests == 0)
    }

    @Test func turningTheCalendarOnAsksOnce() async {
        let calendar = FakeCalendar(access: .notDetermined, grants: true)
        let model = await model(calendar: calendar)
        await model.setUseCalendar(true)
        #expect(model.useCalendar && !model.calendarDenied && calendar.requests == 1)
        #expect(docs.defaults.bool(forKey: "UseCalendar"))

        // Off and on again: the Mac already allows it.
        await model.setUseCalendar(false)
        #expect(!model.useCalendar && !docs.defaults.bool(forKey: "UseCalendar"))
        await model.setUseCalendar(true)
        #expect(model.useCalendar && calendar.requests == 1)

        // Kept for the next launch.
        let again = await self.model(calendar: calendar)
        #expect(again.useCalendar)
        again.checkCalendarAccess()
        #expect(again.useCalendar && calendar.requests == 1)
    }

    @Test func aRefusedCalendarStaysOff() async {
        let calendar = FakeCalendar(access: .notDetermined, grants: false)
        let model = await model(calendar: calendar)
        await model.setUseCalendar(true)
        #expect(!model.useCalendar && model.calendarDenied && calendar.requests == 1)
        #expect(docs.defaults.object(forKey: "UseCalendar") as? Bool == false)
        model.checkCalendarAccess()
        #expect(!model.useCalendar && model.calendarDenied)

        // No recording gets an invitation, a meeting or not.
        for meeting in [true, false] {
            _ = await model.startRecording(meeting: meeting)
            #expect(model.documents.isEmpty)
            await model.stopRecording()
        }

        // Allowed later in System Settings: turning it on works, and the note goes.
        let allowed = ChangingCalendar(.denied)
        let other = await self.model(calendar: allowed)
        await other.setUseCalendar(true)
        #expect(!other.useCalendar && other.calendarDenied)
        allowed.access = .granted
        await other.setUseCalendar(true)
        #expect(other.useCalendar && !other.calendarDenied)
    }

    @Test func accessTakenAwayLaterTurnsTheCalendarOff() async {
        let calendar = ChangingCalendar(.granted)
        let model = await model(calendar: calendar)
        await model.setUseCalendar(true)
        #expect(model.useCalendar && calendar.requests == 0)
        calendar.access = .denied
        model.checkCalendarAccess()
        #expect(!model.useCalendar && model.calendarDenied && !docs.defaults.bool(forKey: "UseCalendar"))
    }

    @Test func accessResetTurnsTheCalendarOffWithoutTheNote() async {
        // Reset in System Settings (or with tccutil) since it was turned on: off, and turning it
        // on asks again.
        let calendar = ChangingCalendar(.granted)
        let model = await model(calendar: calendar)
        await model.setUseCalendar(true)
        calendar.access = .notDetermined
        model.checkCalendarAccess()
        #expect(!model.useCalendar && !model.calendarDenied && !docs.defaults.bool(forKey: "UseCalendar"))

        // Allowed in System Settings after a refusal: the note goes, the switch stays off.
        calendar.access = .denied
        await model.setUseCalendar(true)
        #expect(model.calendarDenied)
        calendar.access = .granted
        model.checkCalendarAccess()
        #expect(!model.useCalendar && !model.calendarDenied)
    }

    @Test func aDamagedRecordingHasNoWordsToEdit() async throws {
        let id = UUID()
        let folder = docs.store.folder(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appendingPathComponent("recording.json"))
        let model = await model()
        #expect(model.recording(id)?.isDamaged == true)
        model.selection = id
        #expect(!model.canEditWords)
        model.editWords()
        model.chooseDocuments()
        #expect(model.prepare == nil && model.addDocumentsRequest == nil)
    }

    @Test func wordsCanBeEditedDuringARecordingOrForTheSelectedOne() async throws {
        let model = await model()
        #expect(!model.canEditWords)
        model.editWords()
        #expect(model.prepare == nil)

        // During a recording: that one, also with a context chosen.
        let id = try #require(await model.startRecording())
        model.selection = model.contexts[0].id
        #expect(model.canEditWords)
        model.editWords()
        #expect(model.prepare == .words(id))
        // Not while the sheet is shown.
        #expect(!model.canEditWords)
        model.prepare = nil
        await model.stopRecording()
        try await fix.waitUntil { model.recording(id)?.state == .ready }

        // Afterwards: only with a recording chosen.
        model.selection = model.contexts[0].id
        #expect(!model.canEditWords)
        model.selection = id
        #expect(model.canEditWords)
        model.editWords()
        #expect(model.prepare == .words(id))
        model.prepare = nil
        try await docs.idle(model)
    }

    @Test func wordsCanBeEditedDuringAnImport() async throws {
        let gate = Gate()
        let models = ModelProvider(isDownloaded: { true }, load: { _ in
            await gate.wait()
            return DocumentIntakeTests.noPieces
        })
        let model = AppModel(store: docs.store, models: models, defaults: docs.defaults)
        await model.start()
        let id = try #require(await model.importFiles([try fix.wav()]).first)
        model.selection = model.contexts[0].id
        #expect(model.queue.first == id && model.canEditWords)
        model.editWords()
        #expect(model.prepare == .words(id))
        model.prepare = nil
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == .recording(id))
        model.addDocumentsRequest = nil

        // Another recording chosen: that one, as on screen.
        let next = try #require(await model.importFiles([try fix.wav()]).first)
        model.selection = next
        #expect(model.queue.first == id)
        model.editWords()
        #expect(model.prepare == .words(next))
        model.prepare = nil
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == .recording(next))
        model.addDocumentsRequest = nil

        gate.open()
        try await fix.waitUntil { model.recording(id)?.state == .ready && model.recording(next)?.state == .ready }
        try await docs.idle(model)
        // A context's page: "Stukken toevoegen…" is for its list.
        model.selection = model.contexts[0].id
        #expect(!model.canEditWords && model.canChooseDocuments)
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == .context(model.contexts[0].id))
    }

    @Test func nothingIsEditedBeforeTheLibraryIsShown() async throws {
        // A recording chosen, with the speech models not downloaded yet: the one-time setup.
        let first = await prepare.model()
        let id = try #require(await first.importFiles([try fix.wav()]).first)
        try await fix.waitUntil { first.recording(id)?.state == .ready }
        try await docs.idle(first)
        await first.saved()
        let models = ModelProvider(isDownloaded: { false }, load: { _ in DocumentIntakeTests.noPieces })
        let model = AppModel(store: docs.store, models: models, defaults: docs.defaults)
        await model.start()
        model.selection = id
        #expect(model.setup != .ready && !model.canEditWords && !model.canChooseDocuments)
        model.editWords()
        model.chooseDocuments()
        #expect(model.prepare == nil && model.addDocumentsRequest == nil)
    }

    @Test func editWordsAndAddDocumentsUseTheSameTarget() async throws {
        let model = await model()
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == nil)

        let ready = try await docs.imported(model)
        let active = try #require(await model.startRecording())
        // The recording being made, not the one chosen.
        model.selection = ready
        model.editWords()
        #expect(model.prepare == .words(active))
        model.prepare = nil
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == .recording(active))
        model.addDocumentsRequest = nil
        await model.stopRecording()
        try await docs.idle(model)

        // Afterwards: the chosen recording.
        model.selection = ready
        model.editWords()
        #expect(model.prepare == .words(ready))
        // No file panel under the sheet.
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == nil)
        model.prepare = nil
        model.chooseDocuments()
        #expect(model.addDocumentsRequest == .recording(ready))
    }
}

/// A calendar whose access the test changes, as System Settings would.
final class ChangingCalendar: CalendarSource, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CalendarAccess
    private var asked = 0

    init(_ access: CalendarAccess) { state = access }

    var access: CalendarAccess {
        get { lock.withLock { state } }
        set { lock.withLock { state = newValue } }
    }

    var requests: Int { lock.withLock { asked } }

    func requestAccess() async -> Bool {
        lock.withLock {
            asked += 1
            return state == .granted
        }
    }

    func currentEvent(at now: Date) -> CalendarEvent? { nil }
}

/// Holds whoever waits until it is opened.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false

    func open() { lock.withLock { isOpen = true } }

    func wait() async {
        while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
