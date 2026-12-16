import EventKit
import Foundation

/// An appointment, as much as a meeting's word list needs (ADR 0010 section 6): nothing else
/// is read from the calendar.
public struct CalendarEvent: Sendable, Hashable {
    public var title: String
    public var notes: String?
    /// The names of the people in it: the organizer and the attendees.
    public var attendees: [String]
    public var start: Date
    public var end: Date
    public var isAllDay: Bool

    public init(
        title: String, notes: String? = nil, attendees: [String] = [], start: Date, end: Date,
        isAllDay: Bool = false
    ) {
        self.title = title
        self.notes = notes
        self.attendees = attendees
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }

    /// Title, notes and names, a line each, for the glossary.
    public var text: String {
        ([title, notes ?? ""] + attendees)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// The event happening now, or starting within `ahead` (D29): not all-day, starting at or
    /// before `now + ahead` and not yet ended. Of several, the one that started last.
    public static func current(in events: [CalendarEvent], at now: Date, ahead: TimeInterval = 600) -> CalendarEvent? {
        var best: CalendarEvent?
        for event in events where !event.isAllDay && event.start <= now + ahead && event.end > now {
            if best.map({ event.start > $0.start }) ?? true { best = event }
        }
        return best
    }
}

/// Whether the app may read the calendar.
public enum CalendarAccess: Sendable {
    case notDetermined, denied, granted
}

/// Where the current appointment comes from: the Mac's calendars, or a fake in tests.
public protocol CalendarSource: Sendable {
    var access: CalendarAccess { get }
    /// Asks for full access to events (the system asks the person once). True when granted.
    func requestAccess() async -> Bool
    /// The event happening now or starting soon; nil without access.
    func currentEvent(at now: Date) -> CalendarEvent?
}

/// The Mac's calendars, through EventKit. Its event store is made the first time it is
/// needed (`requestAccess()`, `currentEvent`), never in `init`, so making one costs nothing
/// until the calendar is used.
public final class EventKitCalendar: CalendarSource, @unchecked Sendable {
    private let lock = NSLock()
    private var madeStore: EKEventStore?

    public init() {}

    /// Whether the store was made (tests).
    var hasStore: Bool { lock.withLock { madeStore != nil } }

    private var store: EKEventStore {
        lock.withLock {
            if let madeStore { return madeStore }
            let store = EKEventStore()
            madeStore = store
            return store
        }
    }

    public var access: CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .notDetermined: .notDetermined
        // Write-only access can't read an event.
        default: .denied
        }
    }

    public func requestAccess() async -> Bool {
        if access == .granted { return true }
        let store = store
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    public func currentEvent(at now: Date) -> CalendarEvent? {
        guard access == .granted else { return nil }
        let store = store
        // Events that started up to a day ago may still be going on.
        let ahead: TimeInterval = 600
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-86_400), end: now.addingTimeInterval(ahead), calendars: nil)
        let events = store.events(matching: predicate).map { event in
            // The organizer is a participant too, but not always among the attendees.
            var names: [String] = []
            for participant in [event.organizer].compactMap(\.self) + (event.attendees ?? []) {
                if let name = Self.name(participant), !names.contains(name) { names.append(name) }
            }
            return CalendarEvent(
                title: event.title ?? "", notes: event.notes, attendees: names,
                start: event.startDate, end: event.endDate, isAllDay: event.isAllDay)
        }
        return CalendarEvent.current(in: events, at: now, ahead: ahead)
    }

    /// A participant's name, else the local part of their address.
    private static func name(_ participant: EKParticipant) -> String? {
        if let name = participant.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        let address = participant.url.absoluteString
        let mailbox = address.hasPrefix("mailto:") ? String(address.dropFirst(7)) : ""
        let local = mailbox.prefix { $0 != "@" }
        return local.isEmpty ? nil : String(local)
    }
}

/// A calendar for tests: its events, and an answer to the question for access.
public final class FakeCalendar: CalendarSource, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CalendarAccess
    private var asked = 0
    private var stored: [CalendarEvent]
    private let grants: Bool

    public init(events: [CalendarEvent] = [], access: CalendarAccess = .granted, grants: Bool = true) {
        stored = events
        state = access
        self.grants = grants
    }

    /// Its events; can be changed during a test.
    public var events: [CalendarEvent] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// How often access was asked for.
    public var requests: Int { lock.withLock { asked } }

    public var access: CalendarAccess { lock.withLock { state } }

    /// Asks once: the answer (`grants`) is remembered, as the system does. Once granted or
    /// denied, asking again gives the same answer.
    public func requestAccess() async -> Bool {
        lock.withLock {
            asked += 1
            if state == .notDetermined { state = grants ? .granted : .denied }
            return state == .granted
        }
    }

    public func currentEvent(at now: Date) -> CalendarEvent? {
        lock.withLock { state == .granted ? CalendarEvent.current(in: stored, at: now) : nil }
    }
}
