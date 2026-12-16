import Foundation
import Testing
@testable import SttKit

struct CalendarTests {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func event(_ title: String, from start: TimeInterval, minutes: TimeInterval = 60, allDay: Bool = false) -> CalendarEvent {
        CalendarEvent(
            title: title, start: now.addingTimeInterval(start * 60),
            end: now.addingTimeInterval((start + minutes) * 60), isAllDay: allDay)
    }

    @Test func theCurrentEventIsTheOneHappeningOrStartingSoon() {
        let going = event("Stuurgroep Zuidrand", from: -30)
        let soon = event("Bewonersavond", from: 5)
        let later = event("Projectteam", from: 15)
        let allDay = event("Studiedag", from: -600, minutes: 1440, allDay: true)
        let ended = event("Ochtendoverleg", from: -90, minutes: 60)

        #expect(CalendarEvent.current(in: [going], at: now) == going)
        #expect(CalendarEvent.current(in: [soon], at: now) == soon)
        #expect(CalendarEvent.current(in: [later], at: now) == nil)
        #expect(CalendarEvent.current(in: [allDay], at: now) == nil)
        #expect(CalendarEvent.current(in: [ended], at: now) == nil)
        // Of several, the one that started last: here the one about to start.
        #expect(CalendarEvent.current(in: [allDay, going, soon, later, ended], at: now) == soon)
        #expect(CalendarEvent.current(in: [later, ended, allDay], at: now) == nil)
        // Ten minutes ahead, by default; exactly at its end, an event is over.
        #expect(CalendarEvent.current(in: [event("Rand", from: 10)], at: now) != nil)
        #expect(CalendarEvent.current(in: [event("Afgelopen", from: -60, minutes: 60)], at: now) == nil)
        #expect(CalendarEvent.current(in: [later], at: now, ahead: 15 * 60) == later)
    }

    @Test func anEventGivesItsTitleNotesAndNames() {
        let invitation = CalendarEvent(
            title: "Stuurgroep Zuidrand", notes: "Agenda:\n1. Aansluiting A27\n2. Stikstof\n",
            attendees: ["Marieke van der Steen", " ", "Jan Bakker"], start: now, end: now.addingTimeInterval(3600))
        #expect(invitation.text == """
            Stuurgroep Zuidrand
            Agenda:
            1. Aansluiting A27
            2. Stikstof
            Marieke van der Steen
            Jan Bakker
            """)
        let bare = CalendarEvent(title: "Overleg", start: now, end: now)
        #expect(bare.text == "Overleg")
    }

    @Test func theFakeCalendarAsksAndRemembers() async {
        let going = event("Stuurgroep Zuidrand", from: -5)

        let refusing = FakeCalendar(events: [going], access: .notDetermined, grants: false)
        #expect(refusing.currentEvent(at: now) == nil)
        #expect(await refusing.requestAccess() == false)
        #expect(refusing.access == .denied)
        // Asked again, the answer stays.
        #expect(await refusing.requestAccess() == false)
        #expect(refusing.requests == 2)
        #expect(refusing.currentEvent(at: now) == nil)

        let granting = FakeCalendar(events: [going], access: .notDetermined)
        #expect(granting.currentEvent(at: now) == nil)
        #expect(await granting.requestAccess())
        #expect(granting.access == .granted)
        #expect(granting.currentEvent(at: now) == going)
        granting.events = []
        #expect(granting.currentEvent(at: now) == nil)

        let granted = FakeCalendar(events: [going])
        #expect(granted.currentEvent(at: now) == going)
    }

    @Test func theMacsCalendarMakesNoStoreUntilItIsUsed() {
        // So `AppModel`'s default makes no event store in tests.
        let calendar: any CalendarSource = EventKitCalendar()
        #expect((calendar as? EventKitCalendar)?.hasStore == false)
    }
}
