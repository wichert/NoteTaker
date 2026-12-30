import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Tries out what sync builds on (see README.md). Arguments, for a run without tapping:
/// `-Record YES` `-Advertise NO` `-Look YES` `-Cloud automatic|manual` `-LogName x.jsonl`,
/// `-LookEvery 3` (seconds between looks, 20 by default) and `-RecordFor 8` (stop and start
/// again all the time, to see how soon a device that has just started is found). `-Readvertise 40`
/// goes on recording, but announces itself anew every 40 seconds: nobody can know it already.
@main
struct TrialApp: App {
    @State private var trial = Trial()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            TrialView(trial: trial).task { await trial.startFromArguments() }
        }
        .onChange(of: phase) { _, phase in trial.phase("\(phase)") }
    }
}

@MainActor @Observable
final class Trial {
    let log: Log
    private let presence: Presence
    private let microphone = Microphone()
    private var cloud: Cloud?
    private var looking: Task<Void, Never>?
    private var pinging: Task<Void, Never>?
    private var readvertising: Task<Void, Never>?
    private(set) var isRecording = false
    var isLooking: Bool { looking != nil }
    private(set) var cloudMode: String?
    /// Off to compare the battery with a recording that doesn't advertise.
    var advertises = true

    init() {
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: "TrialDevice") ?? String(UUID().uuidString.prefix(8))
        defaults.set(id, forKey: "TrialDevice")
        // `-TrialDevice x` as an argument wins: two copies on one Mac are then two devices.
        log = Log(device: id, name: defaults.string(forKey: "LogName") ?? "sync-trial.jsonl")
        presence = Presence(log: log)
    }

    func startFromArguments() async {
        let d = UserDefaults.standard
        log.add("started", ["arguments": ProcessInfo.processInfo.arguments.dropFirst().joined(separator: " ")])
        #if os(iOS)
        // iOS shows no question for a permission while the app isn't in front yet.
        while UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(200)) }
        #endif
        if d.object(forKey: "Advertise") != nil { advertises = d.bool(forKey: "Advertise") }
        let recordFor = d.double(forKey: "RecordFor")
        if recordFor > 0 {
            Task {
                while true {
                    await record(true)
                    try? await Task.sleep(for: .seconds(recordFor))
                    await record(false)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        } else if d.bool(forKey: "Record") {
            await record(true)
        }
        if d.bool(forKey: "Look") { look(true) }
        if let mode = d.string(forKey: "Cloud") { startCloud(automatic: mode == "automatic") }
    }

    func phase(_ phase: String) {
        log.add("phase", ["phase": phase])
        if phase == "active", cloudMode == "manual" { Task { await cloud?.fetch() } }
    }

    func record(_ on: Bool) async {
        guard on != isRecording else { return }
        if on {
            #if os(iOS)
            log.add("microphone", ["permission": Microphone.permission])
            do { try await microphone.start() } catch {
                log.add("microphone", ["error": "\(error)"])
                return
            }
            #endif
            if advertises { presence.advertise() }
            let every = UserDefaults.standard.double(forKey: "Readvertise")
            if advertises, every > 0 {
                readvertising = Task {
                    while true {
                        try? await Task.sleep(for: .seconds(every))
                        guard !Task.isCancelled else { return }
                        presence.stopAdvertising()
                        presence.advertise()
                    }
                }
            }
        } else {
            readvertising?.cancel()
            presence.stopAdvertising()
            #if os(iOS)
            microphone.stop()
            #endif
        }
        isRecording = on
        log.add(on ? "record" : "stop", ["advertises": advertises])
    }

    /// Once every 20 seconds, or `-LookEvery`.
    func look(_ on: Bool) {
        let every = UserDefaults.standard.double(forKey: "LookEvery")
        looking?.cancel()
        looking = !on ? nil : Task {
            while !Task.isCancelled {
                await presence.look()
                try? await Task.sleep(for: .seconds(every > 0 ? every : 20))
            }
        }
    }

    func startCloud(automatic: Bool) {
        guard Cloud.isAvailable, cloud == nil else { return log.add("cloud", ["available": Cloud.isAvailable]) }
        let cloud = Cloud(log: log, automatic: automatic)
        self.cloud = cloud
        cloudMode = automatic ? "automatic" : "manual"
        pinging = Task {
            var n = 0
            while !Task.isCancelled {
                // Every other one is left to the system, to compare.
                if n % 5 == 0 { await cloud.send(now: !automatic || n % 10 == 0) }
                if !automatic { await cloud.fetch() }
                n += 1
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func send() async { await cloud?.send(now: true) }
    func fetch() async { await cloud?.fetch() }
}

struct TrialView: View {
    @Bindable var trial: Trial

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Sync trial \(trial.log.device)").font(.headline)
            Toggle("Record", isOn: Binding(
                get: { trial.isRecording }, set: { on in Task { await trial.record(on) } }))
            Toggle("Advertise while recording", isOn: $trial.advertises).disabled(trial.isRecording)
            Toggle("Look for the other device", isOn: Binding(get: { trial.isLooking }, set: { trial.look($0) }))
            if let mode = trial.cloudMode {
                HStack {
                    Text(verbatim: "iCloud: \(mode)")
                    Button("Send") { Task { await trial.send() } }
                    Button("Fetch") { Task { await trial.fetch() } }
                }
            } else {
                HStack {
                    Button("iCloud automatic") { trial.startCloud(automatic: true) }
                    Button("iCloud manual") { trial.startCloud(automatic: false) }
                }
                .disabled(!Cloud.isAvailable)
            }
            ScrollView {
                Text(verbatim: trial.log.lines.reversed().joined(separator: "\n"))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.bordered)
        .padding()
        .frame(minWidth: 320, minHeight: 420)
    }
}
