#if DEBUG
import AVFoundation
import CoreML
import Foundation
import SttKit

/// The measuring mode's launch arguments (Debug builds only, ADR 0011 "Evidence"). All are off
/// unless given:
///
/// - `-Measure YES`: the probe (``MeasurementProbe``) samples every recording and background job
///   into its folder's `measurements.jsonl`.
/// - `-MeasureRun import|live -MeasureAudio FILE`: an unattended run, with the probe on. `import`
///   imports FILE as a shared file is imported; `live` records it as the microphone
///   (`-MeasureSpeed X`, default 1), then stops and waits for the final pass. Then
///   `Documents/measure/<run>-<timestamp>.json` is written. The app stays open, with the file
///   still for its microphone: the scripts end it (`eval/ios/lib.sh`, `quit_app`).
///   `-MeasureReference JSON`: the reference text, so `eval/wer.py` scores the report.
/// - `-MeasureComputeUnits ane|gpu`: the recognizer's encoder on the Neural Engine (as always)
///   or on the GPU.
/// - `-AudioSessionMode default|measurement` (iOS): ``AudioSession/mode``.
/// - `-FinishInterrupted YES`: every interrupted recording is finished at launch, as "Afronden"
///   does, without a tap (the kill runs, `eval/crash/ios-kill-runs.sh`). Not measuring by itself.
///
/// Relative paths are relative to the app's Documents folder (on iOS `-LibraryFolder`'s too;
/// `-EmptyLibrary YES` empties that one at launch, see ``MeasureLibrary``).
public struct MeasureOptions: Equatable, Sendable {
    public enum Run: String, Sendable { case `import`, live }

    public enum Units: String, Sendable {
        case ane, gpu

        var computeUnits: MLComputeUnits { self == .gpu ? .cpuAndGPU : .cpuAndNeuralEngine }
    }

    public var probe = false
    public var run: Run?
    public var audio: String?
    public var reference: String?
    public var speed = 1.0
    public var computeUnits: Units?
    public var audioSessionMode: String?
    public var finishInterrupted = false

    public init() {}

    /// From the launch arguments (the arguments domain of `defaults`).
    public init(_ defaults: UserDefaults) {
        probe = defaults.bool(forKey: "Measure")
        run = defaults.string(forKey: "MeasureRun").flatMap(Run.init(rawValue:))
        audio = defaults.string(forKey: "MeasureAudio")
        reference = defaults.string(forKey: "MeasureReference")
        if let speed = defaults.string(forKey: "MeasureSpeed").flatMap(Double.init), speed.isFinite, speed > 0 {
            self.speed = speed
        }
        computeUnits = defaults.string(forKey: "MeasureComputeUnits").flatMap(Units.init(rawValue:))
        audioSessionMode = defaults.string(forKey: "AudioSessionMode")
        finishInterrupted = defaults.bool(forKey: "FinishInterrupted")
    }

    /// Whether anything is measured: a run measures too.
    public var isOn: Bool { probe || run != nil }

    /// `path`, relative to `documents` unless it is absolute.
    static func resolve(_ path: String, in documents: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : documents.appendingPathComponent(path)
    }
}

/// `-EmptyLibrary YES` (iOS Debug builds): empties the library of a measuring run before it is
/// opened. Nothing on the Mac can: `devicectl` only empties an app's whole container.
enum MeasureLibrary {
    struct Refused: Error, Equatable {
        let reason: String
    }

    /// Removes what is in the folder `path` (as `-LibraryFolder` gives it), if it is a folder
    /// strictly inside `documents`, named without `.` or `..`, with no symbolic link on the way,
    /// and apart from the person's library (`library`). Throws ``Refused`` otherwise, with nothing
    /// removed. Nothing happens when it doesn't exist.
    static func empty(_ path: String, in documents: URL, except library: URL) throws {
        let names = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // An absolute path, "a//b" and no path at all have an empty name.
        guard !names.contains(where: { ["", ".", ".."].contains($0) }) else {
            throw Refused(reason: "not a folder's name in Documents: \(path)")
        }
        let files = FileManager.default
        var folder = documents
        for name in names {
            folder.appendPathComponent(name, isDirectory: true)
            // Of a link itself, not of what it points to.
            guard let type = try? files.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType else {
                if !files.fileExists(atPath: folder.path) { return }
                throw Refused(reason: "can't be read: \(folder.path)")
            }
            guard type == .typeDirectory else { throw Refused(reason: "not a folder: \(folder.path)") }
        }
        let parts = { (url: URL) in url.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        let target = parts(folder), root = parts(documents), own = parts(library)
        guard target.count > root.count, target.starts(with: root) else { throw Refused(reason: "not in Documents: \(path)") }
        guard !target.starts(with: own), !own.starts(with: target) else { throw Refused(reason: "the person's library: \(path)") }
        for name in try files.contentsOfDirectory(atPath: folder.path) {
            try files.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

/// An unattended measuring run (``MeasureOptions``): it imports or records the audio through the
/// app's own model, with the probe on, and writes a JSON report that `eval/wer.py` reads (`ref`,
/// `hyp`, `audio_s`). It never waits for a tap: without the models it reports that and stops.
@MainActor final class MeasuringRun {
    let options: MeasureOptions
    /// Relative paths start here, and the report goes in its `measure` folder.
    let documents: URL
    /// What the engines run on (``SpeechModels/computeUnits``).
    let computeUnits: [String: String]
    /// Seconds without new audio after which a live run stops anyway.
    var stallSeconds = 15.0

    init(options: MeasureOptions, documents: URL = .documentsDirectory, computeUnits: [String: String]) {
        self.options = options
        self.documents = documents
        self.computeUnits = computeUnits
    }

    /// Runs it and writes the report; returns the report's URL (nil if it could not be written).
    @discardableResult
    func run(_ model: AppModel) async -> URL? {
        let started = Date.now
        reserveRoom()
        var report = header(started: started)
        do {
            try await measure(model, into: &report)
        } catch let failure as Failure {
            report["error"] = failure.message
        } catch {
            report["error"] = String(describing: error)
        }
        report["finished_at"] = Self.timestamp(.now)
        report["peak_footprint_mb"] = ProcessMemory.footprintMB().peak
        return write(report, started: started)
    }

    struct Failure: Error {
        let message: String
    }

    private func measure(_ model: AppModel, into report: inout [String: Any]) async throws {
        guard let run = options.run else { throw Failure(message: "no -MeasureRun") }
        guard let path = options.audio else { throw Failure(message: "no -MeasureAudio") }
        let url = MeasureOptions.resolve(path, in: documents)
        report["audio_file"] = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else { throw Failure(message: "audio not found: \(url.path)") }
        if let reference = options.reference {
            do {
                report["ref"] = try Self.reference(MeasureOptions.resolve(reference, in: documents))
            } catch {
                report["reference_error"] = "\(error)"
            }
        }
        // Never behind the setup screen: no download, no tap.
        guard model.setup == .ready else { throw Failure(message: "models not downloaded") }
        do {
            _ = try await model.readyEngines()
        } catch {
            throw Failure(message: "models could not be loaded: \(error)")
        }
        report["model_load_s"] = model.engineLoadSeconds
        guard let probe = model.probe else { throw Failure(message: "no probe") }
        let id: UUID
        switch run {
        case .import: id = try await importFile(url, model: model)
        case .live: id = try await record(url, model: model, report: &report)
        }
        report["recording_id"] = id.uuidString
        guard let recording = model.recording(id) else { throw Failure(message: "the recording is gone") }
        report["state"] = recording.state.rawValue
        report["audio_s"] = recording.duration
        report["language"] = recording.spokenLanguage.code
        if let track = probe.track(id) { add(track, of: recording, run: run, to: &report) }
        guard recording.state == .ready else { throw Failure(message: recording.failure ?? "not transcribed: \(recording.state)") }
        guard let transcript = await model.transcript(for: id) else { throw Failure(message: "no transcript") }
        report["segments"] = transcript.segments.count
        report["words"] = recording.wordCount
        report["hyp"] = transcript.segments.flatMap(\.sentences).map(\.text).joined(separator: " ")
    }

    /// Imports `url` as a file shared with the app; returns once it is transcribed (or failed).
    private func importFile(_ url: URL, model: AppModel) async throws -> UUID {
        guard let id = await model.importFiles([url]).first else {
            throw Failure(message: model.recordingError ?? "the file could not be added")
        }
        // In the queue before `importFiles` returned, and the probe's track ends before it leaves.
        // Not by the state: that stays "importing" when a failure could not be saved (a full disk).
        while model.queue.contains(id) {
            if model.recording(id) == nil { throw Failure(message: "the recording is gone") }
            try await Task.sleep(for: .milliseconds(250))
        }
        return id
    }

    /// Records `url` as the microphone (``AppModel/live()`` made the input play it), stops at its
    /// end, and returns once the final pass is done.
    private func record(_ url: URL, model: AppModel, report: inout [String: Any]) async throws -> UUID {
        report["speed"] = options.speed
        let length = (try? await AVURLAsset(url: url).load(.duration).seconds).flatMap { $0.isFinite ? $0 : nil }
        // Unattended: little room left (a full-disk run) is "Toch opnemen", not a question.
        guard let id = await model.startRecording(anyway: true) else {
            throw Failure(message: model.recordingError ?? "the recording did not start")
        }
        var last = 0.0
        var since = Date.now
        while let active = model.active, active.id == id, !active.isStopping {
            let recorded = active.status.duration
            if let length, recorded >= length - 0.05 { break }
            if recorded > last {
                last = recorded
                since = .now
            } else if recorded > 0, Date.now.timeIntervalSince(since) > stallSeconds {
                report["audio_stalled_at_s"] = recorded
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        // The app stopped it itself (a full disk, the microphone gone): said in the report, and
        // finished as it would be.
        if model.active?.id != id || model.active?.isStopping == true {
            report["stopped_by_app"] = true
            if let error = model.recordingError { report["recording_error"] = error }
        }
        // Returns once the final pass is done, and the probe's track has ended; a Stop that came
        // already returns at once, so this waits for that one.
        await model.stopRecording()
        while model.active?.id == id { try await Task.sleep(for: .milliseconds(250)) }
        return id
    }

    private func add(_ track: MeasurementProbe.Track, of recording: Recording, run: MeasureOptions.Run, to report: inout [String: Any]) {
        let end = track.ended ?? .now
        let wall = end.timeIntervalSince(track.started)
        let seconds = { (event: String) in track.events[event].map { $0.timeIntervalSince(track.started) } }
        report["wall_s"] = wall
        report["events"] = track.events.mapValues { $0.timeIntervalSince(track.started) }
        report["error_detail"] = track.error
        report["max_sampled_footprint_mb"] = track.samples.map(\.footprintMB).max()
        if let samples = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(track.samples)) {
            report["samples"] = samples
        }
        if let stats = track.stats ?? track.timing?.stats { report["stats"] = Self.json(stats) }
        switch run {
        case .import:
            if wall > 0 { report["rtfx"] = recording.duration / wall }
            if let timing = track.timing {
                report["decode_s"] = timing.decodeSeconds
                report["transcription_s"] = timing.transcriptionSeconds
                report["speakers_s"] = timing.speakerSeconds
                report["speaker_wait_s"] = timing.speakerWaitSeconds
                if timing.transcriptionSeconds > 0 { report["transcription_rtfx"] = recording.duration / timing.transcriptionSeconds }
                if timing.speakerSeconds > 0 { report["speakers_rtfx"] = recording.duration / timing.speakerSeconds }
            }
        case .live:
            report["max_backlog_s"] = track.maxBacklog
            report["backlog"] = track.samples.compactMap { s in
                s.backlog.map { ["elapsed": s.elapsed, "recorded_s": s.recorded ?? 0, "backlog_s": $0] }
            }
            if let stop = seconds("stop") {
                report["stop_to_ready_s"] = wall - stop
                if let speakers = seconds("speakers") {
                    report["last_words_s"] = speakers - stop
                    report["speakers_s"] = wall - speakers
                }
            }
        }
    }

    private func header(started: Date) -> [String: Any] {
        var report: [String: Any] = [
            "run": options.run?.rawValue ?? "none",
            "started_at": Self.timestamp(started),
            "device": DeviceInfo.current,
            "compute_units": computeUnits,
            "optimized": BuildOptimization.isOn,
        ]
        let info = Bundle.main.infoDictionary
        report["app_version"] = info?["CFBundleShortVersionString"]
        report["app_build"] = info?["CFBundleVersion"]
        #if os(iOS)
        report["audio_session_mode"] = AudioSession.shared.mode.rawValue
        #endif
        return report
    }

    private var folder: URL { documents.appendingPathComponent("measure", isDirectory: true) }
    /// Takes up the room the report needs, so a run that fills the disk can still write it.
    private var reserved: URL { folder.appendingPathComponent(".room-for-report") }

    private func reserveRoom() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(count: 4 << 20).write(to: reserved)
    }

    /// `Documents/measure/<run>-<yyyyMMdd-HHmmss>.json`, written whole (a poller never reads half).
    private func write(_ report: [String: Any], started: Date) -> URL? {
        var report = report
        // An exception, not an error, when a number isn't finite: without the measurements then.
        if !JSONSerialization.isValidJSONObject(report) {
            report = header(started: started)
            report["error"] = "the report has values JSON can't hold"
        }
        try? FileManager.default.removeItem(at: reserved)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let url = folder.appendingPathComponent("\(options.run?.rawValue ?? "none")-\(format.string(from: started)).json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
            print("measure report: \(url.path)")
            return url
        } catch {
            print("measure report not written: \(error)")
            return nil
        }
    }

    /// The reference text from a JSON file: `{"ref": "…"}` (as `apple-eval concat` writes),
    /// `{"utterances": [{"transcript" | "ref" | "text": "…"}, …]}` (`eval/make_conversation.py`),
    /// a list of those, or a string.
    static func reference(_ url: URL) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url), options: .fragmentsAllowed)
        func text(_ value: Any) -> String? {
            if let s = value as? String { return s }
            if let list = value as? [Any] {
                let parts = list.compactMap(text)
                return parts.isEmpty ? nil : parts.joined(separator: " ")
            }
            guard let dict = value as? [String: Any] else { return nil }
            for key in ["ref", "transcript", "text"] { if let s = dict[key] as? String { return s } }
            return dict["utterances"].flatMap(text)
        }
        guard let ref = text(object) else { throw Failure(message: "no reference text in \(url.lastPathComponent)") }
        return ref
    }

    static func json(_ stats: SessionHost.Stats) -> [String: Any] {
        [
            "jobs": stats.jobs, "live_jobs": stats.liveJobs, "skipped_live_jobs": stats.skippedLiveJobs,
            "vad_jobs": stats.vadJobs, "engine_s": stats.engineSeconds, "vad_s": stats.vadSeconds,
            "embed_jobs": stats.embedJobs, "embed_s": stats.embedSeconds, "diarization_s": stats.diarizationSeconds,
            "speaker_pass_s": stats.speakerPassSeconds, "scoring_jobs": stats.scoringJobs,
            "scoring_s": stats.scoringSeconds, "candidates_capped": stats.scoringCapped,
        ]
    }

    static func timestamp(_ date: Date) -> String { date.formatted(.iso8601) }
}

/// The device a report was measured on.
enum DeviceInfo {
    static var current: [String: Any] {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let platform = "iOS"
        #else
        let platform = "macOS"
        #endif
        #if targetEnvironment(simulator)
        let simulator = true
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine
        #else
        let simulator = false
        let model = hardwareModel
        #endif
        return [
            "model": model, "simulator": simulator, "platform": platform,
            "os_version": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            "processors": ProcessInfo.processInfo.activeProcessorCount,
            "memory_gb": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
        ]
    }

    /// `iPhone18,1` on a phone; `arm64` on a Mac or in the simulator.
    private static var machine: String {
        var name = utsname()
        uname(&name)
        return withUnsafeBytes(of: &name.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// The phone's `iPhone18,1`, or the Mac's `Mac15,9` (`hw.model`).
    private static var hardwareModel: String {
        #if os(macOS)
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: size)
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        #else
        machine
        #endif
    }
}
#endif
