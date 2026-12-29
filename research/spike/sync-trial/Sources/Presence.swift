import Foundation
import Network

/// The recorder check of the plan, without its encryption: a device that records advertises a
/// Bonjour service, over wifi and directly between devices (AWDL); the other looks for it.
@MainActor
final class Presence {
    static let type = "_ntktrial._tcp"
    private let log: Log
    private var listener: NWListener?
    private var renewal: Task<Void, Never>?
    /// Random for each time, as the real one would be.
    private var name = ""

    init(log: Log) { self.log = log }

    private static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = true
        return p
    }

    private func service() -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["id"] = log.device
        txt["at"] = String(format: "%.2f", Date.now.timeIntervalSince1970)
        return NWListener.Service(name: name, type: Self.type, domain: nil, txtRecord: txt)
    }

    func advertise() {
        guard listener == nil else { return }
        name = UUID().uuidString
        do {
            let listener = try NWListener(using: Self.parameters())
            listener.service = service()
            listener.newConnectionHandler = { $0.cancel() }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.log.add("listener", ["state": "\(state)"]) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            log.add("listener", ["state": "not made: \(error)"])
        }
        renewal = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.listener?.service = self.service()
                self.log.add("renewed")
            }
        }
    }

    func stopAdvertising() {
        renewal?.cancel()
        renewal = nil
        listener?.cancel()
        listener = nil
        log.add("advertising_stopped")
    }

    /// Looks for up to `limit` seconds and logs how long the first other device took. The real
    /// check gives up after 1.5 s; a longer look tells what waiting longer would give.
    ///
    /// A device that left the wifi without a goodbye stays in the system's memory for a long time
    /// (13 minutes and more in run 2). So what wasn't renewed for `-MaxAge` seconds (180) is
    /// passed over, and the look goes on.
    func look(limit: Double = 10) async {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.type, domain: nil), using: Self.parameters())
        let began = ContinuousClock.now
        let (found, continuation) = AsyncStream<[String: String]?>.makeStream()
        let me = log.device
        let maxAge = UserDefaults.standard.double(forKey: "MaxAge")
        let oldest = maxAge > 0 ? maxAge : 180
        let old = Box(0)
        browser.browseResultsChangedHandler = { results, _ in
            old.value = 0
            for r in results {
                guard case .bonjour(let txt) = r.metadata, let id = txt["id"], id != me else { continue }
                guard Date.now.timeIntervalSince1970 - (Double(txt["at"] ?? "") ?? 0) <= oldest else {
                    old.value += 1
                    continue
                }
                continuation.yield([
                    "other": id, "renewed": txt["at"] ?? "",
                    "over": r.interfaces.map(\.name).sorted().joined(separator: ","),
                ])
                return
            }
        }
        let log = log
        browser.stateUpdateHandler = { state in
            // Mostly "waiting(PolicyDenied)": no permission for the local network.
            if case .ready = state { return }
            Task { @MainActor in log.add("browser", ["state": "\(state)"]) }
        }
        browser.start(queue: .main)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(limit))
            continuation.yield(nil)
        }
        var first: [String: String]?
        for await result in found {
            first = result
            break
        }
        timeout.cancel()
        browser.cancel()
        let took = ContinuousClock.now - began
        var values: [String: Any] = ["found": first != nil, "seconds": Double(took.components.seconds)
            + Double(took.components.attoseconds) / 1e18]
        values["old"] = old.value
        if let first {
            values["over"] = first["over"]
            values["age"] = Date.now.timeIntervalSince1970 - (Double(first["renewed"] ?? "") ?? 0)
        }
        log.add("look", values)
    }
}
