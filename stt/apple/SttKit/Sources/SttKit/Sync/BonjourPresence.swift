import CryptoKit
import Foundation
import Network
import os

private let log = Logger(subsystem: "biz.simplon.notetaker", category: "presence")

/// Announces a recording as a Bonjour service, on the network and directly between devices.
///
/// All that is announced is in the service's TXT record, sealed; nobody has to connect. Its name is
/// random for each recording, so a device can't be followed by it.
public final class BonjourPresence: RecorderPresence {
    /// Time for the person to read the system's question and answer it.
    private let permissionTime: Duration

    private let service: String
    private let staleAfter: TimeInterval
    private let now: @Sendable () -> Date
    private let announcer: Announcer
    private let queue = DispatchSerialQueue(label: "biz.simplon.notetaker.presence.look")

    /// `service` has to be in the app's `NSBonjourServices` too. `now` is the clock for when an
    /// announcement was renewed, and whether one is stale.
    public init(
        service: String = "_notulist-rec._tcp", renewEvery: Duration = .seconds(60), staleAfter: TimeInterval = 180,
        permissionTime: Duration = .seconds(20), now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.service = service
        self.permissionTime = permissionTime
        self.staleAfter = staleAfter
        self.now = now
        announcer = Announcer(service: service, renewEvery: renewEvery, now: now)
    }

    deinit { stopAnnouncing() }

    public func announce(_ me: NearbyRecorder, key: Data) {
        announcer.perform { $0.announce(me, key: key) }
    }

    public func stopAnnouncing() {
        announcer.perform { $0.stop() }
    }

    public func look(for time: Duration, me: UUID, key: Data) -> AsyncStream<[NearbyRecorder]> {
        let key = Announcement.sealingKey(from: key)
        return Announcement.look(for: time, me: me, staleAfter: staleAfter, now: now) { hear in
            let browsers = Browsers(service: service, key: key, queue: queue, hear: hear)
            browsers.perform { $0.browse() }
            return { browsers.perform { $0.stop() } }
        }
    }

    /// The system has no way to ask, or to tell the answer: it asks when an app uses the local
    /// network. So this announces a service for a moment and looks for it.
    ///
    /// Finding it means yes. A refusal counts only if it is still there at the end, because the
    /// system may report one for as long as its question is on the screen.
    public func requestPermission() async -> Bool? {
        let name = UUID().uuidString
        guard let listener = try? NWListener(using: .nearby) else { return nil }
        listener.service = NWListener.Service(name: name, type: service)
        listener.newConnectionHandler = { $0.cancel() }
        let browser = NWBrowser(for: .bonjour(type: service, domain: nil), using: .nearby)
        let (found, continuation) = AsyncStream<Void>.makeStream()
        browser.browseResultsChangedHandler = { results, _ in
            let isThere = results.contains {
                if case .service(name, _, _, _) = $0.endpoint { true } else { false }
            }
            if isThere { continuation.yield() }
        }
        listener.start(queue: queue)
        browser.start(queue: queue)
        let timeout = Task {
            try? await Task.sleep(for: permissionTime)
            continuation.finish()
        }
        defer {
            timeout.cancel()
            browser.cancel()
            listener.cancel()
        }
        for await _ in found { return true }
        if case .waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))) = browser.state { return false }
        return nil
    }
}

private extension NWParameters {
    /// Also directly between devices, without a network.
    static var nearby: NWParameters {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        return parameters
    }
}

/// Runs on the queue on which Network reports to it, so that calls and reports are handled one by
/// one, in the order they came.
private protocol OnQueue: Actor {
    nonisolated var queue: DispatchSerialQueue { get }
}

private extension OnQueue {
    /// Without waiting. A `Task` for each call wouldn't keep their order.
    nonisolated func perform(_ work: @escaping @Sendable (isolated Self) -> Void) {
        queue.async { self.assumeIsolated(work) }
    }
}

/// Hears the announcements for one look: with a browser for all interfaces, and one for each
/// interface on which that one finds something.
///
/// A phone that leaves the wifi while it records renews its announcement only directly between
/// devices from then on, and the system still remembers the last one from the wifi. Of a service
/// with two TXT records a browser for all interfaces tells only one, the remembered one.
private actor Browsers: OnQueue {
    private let service: String
    private let key: SymmetricKey
    private let hear: @Sendable ([Announcement]) -> Void
    nonisolated let queue: DispatchSerialQueue
    /// By interface; nil is all of them.
    private var browsers: [NWInterface?: NWBrowser] = [:]
    private var heard: [NWInterface?: [Announcement]] = [:]

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(
        service: String, key: SymmetricKey, queue: DispatchSerialQueue,
        hear: @escaping @Sendable ([Announcement]) -> Void
    ) {
        (self.service, self.key, self.queue, self.hear) = (service, key, queue, hear)
    }

    func browse(on interface: NWInterface? = nil) {
        let parameters = NWParameters.nearby
        parameters.requiredInterface = interface
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: service, domain: nil), using: parameters)
        // Called for a changed TXT record too, with all results as they are now.
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            self?.assumeIsolated { $0.found(results, on: interface) }
        }
        browser.stateUpdateHandler = { state in
            switch state {
            // Mostly no permission for the local network. It goes on by itself once it can.
            case .waiting(let error): log.notice("Can't look for recorders now: \(error, privacy: .public)")
            case .failed(let error): log.error("Looking for recorders failed: \(error, privacy: .public)")
            default: break
            }
        }
        browsers[interface] = browser
        browser.start(queue: queue)
    }

    func stop() {
        for browser in browsers.values { browser.cancel() }
        browsers = [:]
    }

    private func found(_ results: Set<NWBrowser.Result>, on interface: NWInterface?) {
        // One that was stopped may still have something to say.
        guard browsers[interface] != nil else { return }
        heard[interface] = results.compactMap { result in
            guard case .bonjour(let record) = result.metadata else { return nil }
            return Announcement(record, key: key)
        }
        hear(heard.values.flatMap(\.self))
        for one in results.flatMap(\.interfaces) where browsers[one] == nil { browse(on: one) }
    }
}

/// Keeps this device's announcement up.
private actor Announcer: OnQueue {
    private struct Current {
        var me: NearbyRecorder
        let key: Data
        let sealingKey: SymmetricKey
        /// Of the service. The same for the whole recording, also on a new listener.
        let name = UUID().uuidString
    }

    /// How often a listener that failed is tried again, until the next renewal.
    private static let retries = 3

    private let service: String
    private let renewEvery: Duration
    private let now: @Sendable () -> Date
    nonisolated let queue: DispatchSerialQueue
    private var current: Current?
    private var listener: NWListener?
    private var failures = 0
    private var renewal: Task<Void, Never>?
    private var retry: Task<Void, Never>?

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    init(service: String, renewEvery: Duration, now: @escaping @Sendable () -> Date) {
        self.service = service
        self.renewEvery = renewEvery
        self.now = now
        queue = DispatchSerialQueue(label: "biz.simplon.notetaker.presence.announce")
    }

    func announce(_ me: NearbyRecorder, key: Data) {
        if let current, current.key == key, current.me.device.id == me.device.id,
           current.me.startedAt == me.startedAt {
            self.current?.me = me
            renew()
            return
        }
        stop()
        current = Current(me: me, key: key, sealingKey: Announcement.sealingKey(from: key))
        listen()
        renewal = Task { [weak self, renewEvery] in
            while true {
                try? await Task.sleep(for: renewEvery)
                guard !Task.isCancelled else { return }
                await self?.renewOnTime()
            }
        }
    }

    func stop() {
        renewal?.cancel()
        retry?.cancel()
        listener?.cancel()
        (current, listener, renewal, retry) = (nil, nil, nil, nil)
        failures = 0
    }

    private func renewOnTime() {
        // Stopped while this waited for its turn.
        guard !Task.isCancelled else { return }
        renew()
    }

    /// The same service with a new TXT record. If its listener was given up, a new one: by now the
    /// network may be back.
    private func renew() {
        if let listener {
            listener.service = sealedService()
        } else if retry == nil {
            failures = 0
            listen()
        }
    }

    private func sealedService() -> NWListener.Service? {
        guard let current else { return nil }
        do {
            let record = try Announcement(recorder: current.me, renewedAt: now()).sealed(with: current.sealingKey)
            return NWListener.Service(name: current.name, type: service, txtRecord: record)
        } catch {
            log.error("Can't seal the announcement: \(error, privacy: .public)")
            return nil
        }
    }

    private func listen() {
        do {
            let listener = try NWListener(using: .nearby)
            listener.service = sealedService()
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                self?.assumeIsolated { $0.listener(listener, is: state) }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            failed(error)
        }
    }

    private func listener(_ listener: NWListener?, is state: NWListener.State) {
        // One that was stopped may still have something to say.
        guard let listener, listener === self.listener else { return }
        switch state {
        // Mostly no permission for the local network. It goes on by itself once it can.
        case .waiting(let error): log.notice("Can't announce the recording now: \(error, privacy: .public)")
        case .failed(let error):
            listener.cancel()
            self.listener = nil
            failed(error)
        default: break
        }
    }

    private func failed(_ error: Error) {
        log.error("Announcing the recording failed: \(error, privacy: .public)")
        failures += 1
        guard failures <= Self.retries else { return }
        let wait = Duration.seconds(1 << (failures - 1))
        retry = Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.tryAgain()
        }
    }

    private func tryAgain() {
        guard !Task.isCancelled else { return }
        retry = nil
        listen()
    }
}
