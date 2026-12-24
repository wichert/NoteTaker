import Foundation
import SttKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// One line of a recording's `measurements.jsonl` (ADR 0011, "Evidence"): what the app was doing,
/// how much memory it took, and how warm and charged the device was. Keys in snake_case; absent
/// values (no battery on a Mac or in the simulator, no backlog for an import) are left out.
public struct MeasurementSample: Codable, Equatable, Sendable {
    /// Why it was taken: `tick` (every 10 s), or a change: `start`, `pause`, `resume`,
    /// `interruption`, `interruption_end`, `resume_refused`, `finishing_waits`, `background`, `foreground`, `thermal`, `battery`,
    /// `low_power`, `stop`, `speakers`, and at the end `ready`, `failed` or `stopped`.
    public var event: String
    /// Wall-clock time, seconds since 1970.
    public var time: Double
    /// Seconds since the recording or job began to be measured.
    public var elapsed: Double
    public var recording: UUID
    /// `starting`, `recording`, `paused_person`, `paused_call`, `paused_other_app`,
    /// `paused_unavailable`, `last_words`, `speakers` (the final pass after Stop), `importing`,
    /// `finishing` (an interrupted recording), or the end event.
    public var phase: String
    /// The job's progress, 0...1.
    public var progress: Double?
    /// Seconds of audio recorded (or the file's length, once decoded).
    public var recorded: Double?
    /// Audio recorded but not yet transcribed, in seconds (as `apple-eval live` reports it).
    public var backlog: Double?
    /// Physical footprint now and its peak so far (MB, ``ProcessMemory``).
    public var footprintMB: Double
    public var peakFootprintMB: Double
    /// `ProcessInfo.thermalState`: `nominal`, `fair`, `serious` or `critical`.
    public var thermal: String
    /// 0...1 (iOS on a device).
    public var batteryLevel: Double?
    /// `unplugged`, `charging`, `full` or `unknown` (iOS).
    public var batteryState: String?
    /// `active`, `inactive` or `background` (`unknown` without an app, as in tests on a Mac).
    public var appState: String
    public var lowPower: Bool

    enum CodingKeys: String, CodingKey {
        case event, time, elapsed, recording, phase, progress
        case recorded = "recorded_s"
        case backlog = "backlog_s"
        case footprintMB = "footprint_mb"
        case peakFootprintMB = "peak_footprint_mb"
        case thermal
        case batteryLevel = "battery_level"
        case batteryState = "battery_state"
        case appState = "app_state"
        case lowPower = "low_power"
    }

    /// One JSON line (no newline), keys sorted.
    public func line() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    static func name(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}

/// The measuring mode's probe (Debug builds launched with `-Measure YES`, ADR 0011): while a
/// recording is made or a background job (a final pass, an import) runs, it samples every 10 s,
/// and at each change, into `measurements.jsonl` in the recording's folder. It runs inside the
/// recording's or job's own lifetime (no background mode of its own), so it goes on with the
/// screen locked. ``AppModel/probe`` is nil otherwise: then nothing is measured.
@MainActor final class MeasurementProbe {
    enum Kind: String, Sendable { case recording, importing, finishing }

    /// What was measured for one recording or job.
    struct Track {
        let kind: Kind
        let started: Date
        var ended: Date?
        /// How it ended: `ready`, `failed`, `stopped`.
        var outcome: String?
        /// What made it fail, with the system's own codes: a recording keeps only the sentence a
        /// person reads.
        var error: String?
        var samples: [MeasurementSample] = []
        /// When each event first came.
        var events: [String: Date] = [:]
        /// The largest backlog seen in any status (not only in samples).
        var maxBacklog = 0.0
        /// The host's counts and engine times, when it is done.
        var stats: SessionHost.Stats?
        var timing: RecordingImport.Timing?
        /// Set by an event (`speakers` for an interrupted recording being finished).
        var phase: String?
    }

    nonisolated static let fileName = "measurements.jsonl"

    weak var model: AppModel?
    let interval: Duration
    private(set) var tracks: [UUID: Track] = [:]
    private var ticker: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(model: AppModel, interval: Duration = .seconds(10)) {
        self.model = model
        self.interval = interval
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        let center = NotificationCenter.default
        let changes: [(Notification.Name, String)] = [
            (UIApplication.didEnterBackgroundNotification, "background"),
            (UIApplication.willEnterForegroundNotification, "foreground"),
            (UIDevice.batteryStateDidChangeNotification, "battery"),
        ]
        for (name, event) in changes {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.note(event) }
            })
        }
        #endif
        // Posted on any thread: handled on the main queue.
        let anywhere: [(Notification.Name, String)] = [
            (ProcessInfo.thermalStateDidChangeNotification, "thermal"),
            (Notification.Name.NSProcessInfoPowerStateDidChange, "low_power"),
        ]
        for (name, event) in anywhere {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.note(event) }
            })
        }
    }

    isolated deinit {
        ticker?.cancel()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func track(_ id: UUID) -> Track? { tracks[id] }

    /// A recording or job begins: its first sample, and the ticks from now on. Again for one
    /// measured before (a crashed recording finished later) starts a new track, appended to the
    /// same file.
    func begin(_ id: UUID, kind: Kind) {
        if let track = tracks[id], track.ended == nil { return }
        tracks[id] = Track(kind: kind, started: .now)
        sample("start", for: id)
        tick()
    }

    /// A change: sampled now, for `id` or else every recording or job going on.
    func note(_ event: String, for id: UUID? = nil) {
        let ids = id.map { [$0] } ?? tracks.filter { $0.value.ended == nil }.map(\.key)
        for id in ids where tracks[id]?.ended == nil {
            if tracks[id]?.events[event] == nil { tracks[id]?.events[event] = .now }
            if event == "speakers", tracks[id]?.kind != .recording { tracks[id]?.phase = "speakers" }
            sample(event, for: id)
        }
    }

    /// A status of the recording being made: only its backlog is kept (statuses come many times
    /// a second; samples are taken on ticks).
    func status(_ status: LiveRecording.Status, for id: UUID) {
        guard tracks[id]?.ended == nil, let max = tracks[id]?.maxBacklog, status.backlog > max else { return }
        tracks[id]?.maxBacklog = status.backlog
    }

    func record(stats: SessionHost.Stats, for id: UUID) { tracks[id]?.stats = stats }
    func record(timing: RecordingImport.Timing, for id: UUID) { tracks[id]?.timing = timing }

    func record(error: Error, for id: UUID) { tracks[id]?.error = String(reflecting: error as NSError) }

    /// The recording or job is over (`ready`, `failed`, `stopped`): its last sample.
    func end(_ id: UUID, _ outcome: String) {
        guard tracks[id]?.ended == nil, tracks[id] != nil else { return }
        tracks[id]?.events[outcome] = .now
        sample(outcome, for: id, phase: outcome)
        tracks[id]?.ended = .now
        tracks[id]?.outcome = outcome
        tick()
    }

    /// Samples every ``interval`` while anything is measured.
    private func tick() {
        let open = tracks.values.contains { $0.ended == nil }
        if !open {
            ticker?.cancel()
            ticker = nil
        } else if ticker == nil {
            let interval = interval
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard !Task.isCancelled, let self else { return }
                    for (id, track) in self.tracks where track.ended == nil { self.sample("tick", for: id) }
                }
            }
        }
    }

    private func sample(_ event: String, for id: UUID, phase: String? = nil) {
        guard let track = tracks[id] else { return }
        let now = Date.now
        let state = self.state(of: id, track: track)
        let memory = ProcessMemory.footprintMB()
        var sample = MeasurementSample(
            event: event, time: now.timeIntervalSince1970, elapsed: now.timeIntervalSince(track.started),
            recording: id, phase: phase ?? state.phase, progress: state.progress, recorded: state.recorded,
            backlog: state.backlog, footprintMB: memory.now, peakFootprintMB: memory.peak,
            thermal: MeasurementSample.name(ProcessInfo.processInfo.thermalState), batteryLevel: nil,
            batteryState: nil, appState: Self.appState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        #if os(iOS)
        let device = UIDevice.current
        // -1 where it isn't known (the simulator).
        if device.batteryLevel >= 0 { sample.batteryLevel = Double(device.batteryLevel) }
        sample.batteryState = switch device.batteryState {
        case .unplugged: "unplugged"
        case .charging: "charging"
        case .full: "full"
        default: "unknown"
        }
        #endif
        tracks[id]?.samples.append(sample)
        if let backlog = sample.backlog, backlog > (tracks[id]?.maxBacklog ?? 0) { tracks[id]?.maxBacklog = backlog }
        write(sample, for: id)
    }

    private struct State {
        var phase: String
        var progress: Double?
        var recorded: Double?
        var backlog: Double?
    }

    private func state(of id: UUID, track: Track) -> State {
        guard let model else { return State(phase: track.kind.rawValue) }
        if let active = model.active, active.id == id {
            let phase: String
            var progress: Double?
            if active.isStopping {
                phase = active.speakerProgress != nil ? "speakers" : "last_words"
                progress = active.overallFinishingProgress
            } else if active.isStarting {
                phase = "starting"
            } else if let pause = active.pause {
                phase = switch pause {
                case .person: "paused_person"
                case .call: "paused_call"
                case .otherApp: "paused_other_app"
                case .unavailable: "paused_unavailable"
                }
            } else {
                phase = "recording"
            }
            return State(phase: phase, progress: progress, recorded: active.status.duration, backlog: active.status.backlog)
        }
        // The model learns an import's length only at its end: until then, the 16 kHz file's.
        var duration = model.recording(id)?.duration ?? 0
        if duration <= 0 { duration = AppModel.recordedLength(at: model.store.analysisURL(for: id)) ?? 0 }
        return State(
            phase: track.phase ?? track.kind.rawValue, progress: model.importProgress[id],
            recorded: duration > 0 ? duration : nil)
    }

    private static var appState: String {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
        #elseif os(macOS)
        // No app in a test run.
        guard let app = NSApp else { return "unknown" }
        return app.isActive ? "active" : "inactive"
        #else
        "unknown"
        #endif
    }

    /// Appended to the recording's `measurements.jsonl`; a recording whose folder is gone
    /// (deleted, a start that was cancelled) keeps its samples in memory only.
    private func write(_ sample: MeasurementSample, for id: UUID) {
        guard let model, let line = try? sample.line() else { return }
        let folder = model.store.folder(for: id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let url = folder.appendingPathComponent(Self.fileName)
        let data = Data((line + "\n").utf8)
        if let file = try? FileHandle(forWritingTo: url) {
            defer { try? file.close() }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}
