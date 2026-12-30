import Foundation

/// A device of this person that is recording nearby.
public struct NearbyRecorder: Sendable, Hashable {
    public var device: RecordingDevice
    public var startedAt: Date
    /// Past the first look: it goes on whatever it finds.
    public var isSettled: Bool

    public init(device: RecordingDevice, startedAt: Date, isSettled: Bool) {
        self.device = device
        self.startedAt = startedAt
        self.isSettled = isSettled
    }
}

/// How a person's devices know of each other that they record (ADR 0012), without the internet.
/// Nothing here fails for the caller: a missed meeting is worse than two recordings of it.
public protocol RecorderPresence: Sendable {
    /// Announces that this device records, or changes what is announced. Returns at once;
    /// failures are only logged.
    func announce(_ me: NearbyRecorder, key: Data)
    func stopAnnouncing()
    /// The person's other devices that record nearby, every time that list changes (the first time
    /// only when there is one), until the time is over or the reader stops. Never `me`.
    func look(for time: Duration, me: UUID, key: Data) -> AsyncStream<[NearbyRecorder]>
    /// Makes the system ask for the local network, if it hasn't. False when it is refused, true
    /// when allowed, nil when that isn't known in time.
    func requestPermission() async -> Bool?
}

/// What a device announced, and when it last did.
struct Announcement: Equatable, Sendable {
    var recorder: NearbyRecorder
    var renewedAt: Date

    /// The other devices that record now, the longest recording first.
    ///
    /// The system remembers the announcement of a device that crashed or left the network for a
    /// quarter of an hour and more. So one that wasn't renewed for `staleAfter` seconds doesn't
    /// count, and neither does one from as far in the future: that clock can't be compared. A
    /// device that started again after a crash has two; the newest one is what it does now.
    static func others(
        in all: [Announcement], me: UUID, now: Date, staleAfter: TimeInterval
    ) -> [NearbyRecorder] {
        var newest: [UUID: Announcement] = [:]
        for one in all where one.recorder.device.id != me {
            guard abs(now.timeIntervalSince(one.renewedAt)) <= staleAfter else { continue }
            if let known = newest[one.recorder.device.id], known.renewedAt >= one.renewedAt { continue }
            newest[one.recorder.device.id] = one
        }
        return newest.values.map(\.recorder).sorted {
            ($0.startedAt, $0.device.id.uuidString) < ($1.startedAt, $1.device.id.uuidString)
        }
    }

    /// A look, whatever the announcements come from. `listen` starts hearing them, hands over all
    /// there are at every change, and returns what stops it. `now` is the clock for what is stale.
    static func look(
        for time: Duration, me: UUID, staleAfter: TimeInterval, now: @escaping @Sendable () -> Date = { .now },
        listen: (@escaping @Sendable ([Announcement]) -> Void) -> @Sendable () -> Void
    ) -> AsyncStream<[NearbyRecorder]> {
        // Nil is a tick of the clock: nobody tells when an announcement becomes stale.
        let (heard, hear) = AsyncStream<[Announcement]?>.makeStream()
        let stop = listen { hear.yield($0) }
        let clock = Task {
            let end = ContinuousClock.now + time
            while !Task.isCancelled, ContinuousClock.now < end {
                try? await Task.sleep(until: min(end, .now + .seconds(1)), clock: .continuous)
                hear.yield(nil)
            }
            hear.finish()
        }
        let (stream, continuation) = AsyncStream<[NearbyRecorder]>.makeStream()
        continuation.onTermination = { _ in
            clock.cancel()
            hear.finish()
            stop()
        }
        Task {
            var all: [Announcement] = []
            var last: [NearbyRecorder] = []
            // Per device, the start of the recording that was seen settled. It stays so: each
            // interface brings a change at its own moment, and an older announcement can come last.
            var settled: [UUID: Date] = [:]
            for await news in heard {
                if let news { all = news }
                var list = others(in: all, me: me, now: now(), staleAfter: staleAfter)
                for i in list.indices {
                    if list[i].isSettled { settled[list[i].device.id] = list[i].startedAt }
                    list[i].isSettled = settled[list[i].device.id] == list[i].startedAt
                }
                guard list != last else { continue }
                last = list
                continuation.yield(list)
            }
            continuation.finish()
        }
        return stream
    }
}
