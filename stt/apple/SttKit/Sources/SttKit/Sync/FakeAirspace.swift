import Foundation
import os

/// A room for tests: devices with a presence from the same airspace are near each other. It uses no
/// network, and what is announced is seen at once unless there is a `delay`.
public final class FakeAirspace: Sendable {
    fileprivate struct Sighting {
        var recorder: NearbyRecorder
        var key: Data
        /// Nil for a device that is still there, and so renews what it announces.
        var renewedAt: Date?
    }

    private struct Listener {
        var key: Data
        var hear: @Sendable ([Announcement]) -> Void
    }

    private struct State {
        var delay: Duration = .zero
        var permission: Bool? = true
        var longestLook: Duration?
        var clockAhead: TimeInterval = 0
        var sightings: [UUID: Sighting] = [:]
        var listeners: [UUID: Listener] = [:]
        /// Counts what the devices did, and per device what of it the others know: with a delay,
        /// what was announced before a stop may not show up after it.
        var steps = 0
        var known: [UUID: Int] = [:]

        mutating func nextStep() -> Int {
            steps += 1
            return steps
        }

        func tellAll() {
            for listener in listeners.values { listener.hear(heard(with: listener.key)) }
        }

        func heard(with key: Data) -> [Announcement] {
            guard permission != false else { return [] }
            return sightings.values.filter { $0.key == key }.map {
                Announcement(recorder: $0.recorder, renewedAt: $0.renewedAt ?? .now + clockAhead)
            }
        }
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(delay: Duration = .zero) {
        state = OSAllocatedUnfairLock(initialState: State(delay: delay))
    }

    /// How long it takes before the others see what a device announces. A stop is seen at once.
    public var delay: Duration {
        get { state.withLock { $0.delay } }
        set { state.withLock { $0.delay = newValue } }
    }

    /// The person's answer about the local network, for all devices here. When it is false, nobody
    /// sees anybody; nil only means that asking gives no answer.
    public var permission: Bool? {
        get { state.withLock { $0.permission } }
        set {
            state.withLock {
                $0.permission = newValue
                $0.tellAll()
            }
        }
    }

    /// Ends every look after this time, however long was asked for, so that a test needn't wait for
    /// it. Nil, as it is at first, leaves the looks as they are.
    public var longestLook: Duration? {
        get { state.withLock { $0.longestLook } }
        set { state.withLock { $0.longestLook = newValue } }
    }

    /// How far the devices' clock is ahead of the real one: a test sets it instead of waiting until
    /// an announcement is stale. A look that is going on sees it within a second.
    public var clockAhead: TimeInterval {
        get { state.withLock { $0.clockAhead } }
        set { state.withLock { $0.clockAhead = newValue } }
    }

    /// For one device.
    public func presence() -> FakePresence { FakePresence(airspace: self) }

    /// Leaves an announcement behind that nobody renews or takes away: a device that crashed, or
    /// left the network. As with the real one, it is seen until 3 minutes after `renewedAt`.
    public func leaveBehind(_ recorder: NearbyRecorder, key: Data, renewedAt: Date) {
        state.withLock {
            $0.sightings[UUID()] = Sighting(recorder: recorder, key: key, renewedAt: renewedAt)
            $0.tellAll()
        }
    }

    fileprivate func announce(_ me: NearbyRecorder, key: Data, by presence: UUID) {
        let (step, delay) = state.withLock { ($0.nextStep(), $0.delay) }
        guard delay > .zero else { return show(me, key: key, by: presence, step: step) }
        Task {
            try? await Task.sleep(for: delay)
            show(me, key: key, by: presence, step: step)
        }
    }

    private func show(_ me: NearbyRecorder, key: Data, by presence: UUID, step: Int) {
        state.withLock {
            guard step > $0.known[presence] ?? 0 else { return }
            $0.known[presence] = step
            $0.sightings[presence] = Sighting(recorder: me, key: key)
            $0.tellAll()
        }
    }

    fileprivate func stop(_ presence: UUID) {
        state.withLock {
            $0.known[presence] = $0.nextStep()
            $0.sightings[presence] = nil
            $0.tellAll()
        }
    }

    fileprivate func look(for time: Duration, me: UUID, key: Data) -> AsyncStream<[NearbyRecorder]> {
        let time = min(time, longestLook ?? time)
        return Announcement.look(for: time, me: me, staleAfter: 180, now: { .now + self.clockAhead }) { hear in
            let id = UUID()
            state.withLock {
                $0.listeners[id] = Listener(key: key, hear: hear)
                hear($0.heard(with: key))
            }
            return { self.state.withLock { $0.listeners[id] = nil } }
        }
    }

    /// What is announced and seen now, by any device.
    public var announced: [NearbyRecorder] { state.withLock { $0.sightings.values.map(\.recorder) } }

    /// How many looks are going on.
    var looks: Int { state.withLock { $0.listeners.count } }
}

/// One device in a ``FakeAirspace``.
public final class FakePresence: RecorderPresence {
    private let airspace: FakeAirspace
    private let id = UUID()

    fileprivate init(airspace: FakeAirspace) { self.airspace = airspace }

    public func announce(_ me: NearbyRecorder, key: Data) { airspace.announce(me, key: key, by: id) }

    public func stopAnnouncing() { airspace.stop(id) }

    public func look(for time: Duration, me: UUID, key: Data) -> AsyncStream<[NearbyRecorder]> {
        airspace.look(for: time, me: me, key: key)
    }

    public func requestPermission() async -> Bool? { airspace.permission }
}
