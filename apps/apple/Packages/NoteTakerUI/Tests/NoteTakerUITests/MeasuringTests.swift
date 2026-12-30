import AVFoundation
import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// The measuring mode (ADR 0011 "Evidence", Debug builds): the probe's samples, the runs'
/// reports (read by `eval/wer.py`: `ref`, `hyp`, `audio_s`), and that it is off by default.
@MainActor
struct MeasuringTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIMeasure-\(UUID().uuidString)")
    var documents: URL { base.appendingPathComponent("Documents", isDirectory: true) }
    var library: URL { base.appendingPathComponent("Library", isDirectory: true) }

    /// `seconds` of tone and silence, alternating per second, as a 48 kHz WAV in Documents.
    func wav(_ name: String, seconds: Int) throws -> URL {
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let url = documents.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let n = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for i in 0..<Int(n) {
            buffer.floatChannelData![0][i] = (i / 48_000) % 2 == 1 ? 0.3 * sin(Float(i) * 0.06) : 0
        }
        try file.write(from: buffer)
        return url
    }

    /// The report the run writes, once it is there. A long wait: in CI every test runs at once,
    /// and half a second of work can take a minute.
    func report() async throws -> [String: Any] {
        let folder = documents.appendingPathComponent("measure")
        for _ in 0..<10_000 {
            if let name = try? FileManager.default.contentsOfDirectory(atPath: folder.path).first(where: { $0.hasSuffix(".json") }) {
                let data = try Data(contentsOf: folder.appendingPathComponent(name))
                return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("no report in \(folder.path)")
        return [:]
    }

    func options(_ run: MeasureOptions.Run, audio: String, reference: String? = nil) -> MeasureOptions {
        var options = MeasureOptions()
        options.run = run
        options.audio = audio
        options.reference = reference
        return options
    }

    @Test func aSampleIsOneJSONLineInSnakeCase() throws {
        let id = UUID()
        let sample = MeasurementSample(
            event: "tick", time: 1_766_000_000.5, elapsed: 20, recording: id, phase: "recording", progress: nil,
            recorded: 19.9, backlog: 0.4, footprintMB: 312.5, peakFootprintMB: 655, thermal: "fair",
            batteryLevel: 0.81, batteryState: "unplugged", appState: "background", lowPower: false)
        let line = try sample.line()
        #expect(!line.contains("\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(Set(object.keys) == [
            "event", "time", "elapsed", "recording", "phase", "recorded_s", "backlog_s", "footprint_mb",
            "peak_footprint_mb", "thermal", "battery_level", "battery_state", "app_state", "low_power",
        ])
        #expect(object["recording"] as? String == id.uuidString)
        #expect(object["backlog_s"] as? Double == 0.4)
        #expect(object["app_state"] as? String == "background")
        // What isn't known is left out (no progress here).
        #expect(object["progress"] == nil)
        #expect(try JSONDecoder().decode(MeasurementSample.self, from: Data(line.utf8)) == sample)
        #expect(MeasurementSample.name(.serious) == "serious")
    }

    @Test func measuringIsOffByDefault() throws {
        let defaults = try #require(UserDefaults(suiteName: "NoteTakerUIMeasure-\(UUID().uuidString)"))
        let options = MeasureOptions(defaults)
        #expect(options == MeasureOptions())
        #expect(!options.isOn)
        #expect(options.run == nil && options.speed == 1 && options.computeUnits == nil)

        let model = AppModel(store: RecordingStore(baseDirectory: library), models: .fake)
        #expect(model.probe == nil)
        model.measure(options, computeUnits: [:], documents: documents)
        #expect(model.probe == nil && model.measuringRun == nil)

        // The launch arguments, as UserDefaults reads them.
        defaults.set("YES", forKey: "Measure")
        defaults.set("live", forKey: "MeasureRun")
        defaults.set("talk.wav", forKey: "MeasureAudio")
        defaults.set("8", forKey: "MeasureSpeed")
        defaults.set("gpu", forKey: "MeasureComputeUnits")
        defaults.set("measurement", forKey: "AudioSessionMode")
        defaults.set("YES", forKey: "FinishInterrupted")
        let given = MeasureOptions(defaults)
        #expect(given.probe && given.isOn && given.run == .live && given.audio == "talk.wav")
        #expect(given.finishInterrupted && !options.finishInterrupted)
        #expect(given.speed == 8 && given.computeUnits == .gpu && given.audioSessionMode == "measurement")
        // A speed JSON can't hold would lose the report.
        for speed in ["inf", "nan", "0", "-1"] {
            defaults.set(speed, forKey: "MeasureSpeed")
            #expect(MeasureOptions(defaults).speed == 1, "\(speed)")
        }
        #expect(MeasureOptions.resolve("talk.wav", in: documents) == documents.appendingPathComponent("talk.wav"))
        #expect(MeasureOptions.resolve("/tmp/x.wav", in: documents).path == "/tmp/x.wav")
    }

    @Test(.timeLimit(.minutes(10)))
    func aRunWithoutTheModelsReportsThatAndStops() async throws {
        _ = try wav("talk.wav", seconds: 2)
        let models = ModelProvider(isDownloaded: { false }, load: { _ in throw CancellationError() })
        let model = AppModel(store: RecordingStore(baseDirectory: library), models: models)
        model.measure(options(.import, audio: "talk.wav"), computeUnits: [:], documents: documents)
        await model.start()
        #expect(model.setup == .needed)
        let report = try await report()
        #expect(report["run"] as? String == "import")
        #expect(report["error"] as? String == "models not downloaded")
        #expect(report["hyp"] == nil)
        // Nothing was imported behind the setup screen.
        #expect(model.recordings.isEmpty)
    }

    @Test func anImportRunReportsWhatWerReads() async throws {
        _ = try wav("talk.wav", seconds: 8)
        let ref = documents.appendingPathComponent("talk.json")
        try Data(#"{"utterances": [{"transcript": "een twee"}, {"transcript": "drie"}]}"#.utf8).write(to: ref)
        let model = AppModel(store: RecordingStore(baseDirectory: library), models: .fake)
        model.measure(options(.import, audio: "talk.wav", reference: "talk.json"), computeUnits: ["asr_encoder": "x"], documents: documents)
        #expect(model.probe != nil)
        await model.start()
        let report = try await report()
        #expect(report["error"] == nil)
        #expect(report["run"] as? String == "import")
        #expect(report["state"] as? String == "ready")
        // eval/wer.py: ref, hyp, audio_s.
        #expect(report["ref"] as? String == "een twee drie")
        #expect((report["hyp"] as? String)?.isEmpty == false)
        #expect(abs((report["audio_s"] as? Double ?? 0) - 8) < 0.1)
        #expect((report["wall_s"] as? Double ?? 0) > 0)
        #expect((report["rtfx"] as? Double ?? 0) > 0)
        #expect(report["transcription_s"] is Double && report["speakers_s"] is Double && report["decode_s"] is Double)
        #expect(report["model_load_s"] is Double)
        #expect(report["optimized"] as? Bool == BuildOptimization.isOn)
        #expect((report["peak_footprint_mb"] as? Double ?? 0) > 0)
        #expect((report["compute_units"] as? [String: String]) == ["asr_encoder": "x"])
        let device = try #require(report["device"] as? [String: Any])
        #expect(device["model"] is String && device["os_version"] is String && device["simulator"] is Bool)
        let samples = try #require(report["samples"] as? [[String: Any]])
        #expect(samples.first?["event"] as? String == "start")
        #expect(samples.last?["event"] as? String == "ready")

        // The same samples in the recording's folder, one per line.
        let id = try #require((report["recording_id"] as? String).flatMap(UUID.init))
        let lines = try String(contentsOf: model.store.folder(for: id).appendingPathComponent("measurements.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        let decoded = try lines.map { try JSONDecoder().decode(MeasurementSample.self, from: Data($0.utf8)) }
        #expect(decoded.count == samples.count)
        #expect(decoded.allSatisfy { $0.recording == id })
        #expect(decoded.first?.phase == "importing")
    }

    /// A full disk: the import fails, and that can't be saved either, so the recording stays
    /// "importing". The run still ends with a report.
    @Test(.timeLimit(.minutes(10)))
    func anImportWhoseFailureCannotBeSavedIsReported() async throws {
        _ = try wav("talk.wav", seconds: 8)
        let recordings = RecordingStore(baseDirectory: library).root
        let engines = Engines(asr: BrokenEngine(recordings: recordings), vad: FakeVoiceActivityDetector())
        let model = AppModel(
            store: RecordingStore(baseDirectory: library), models: ModelProvider(isDownloaded: { true }, load: { _ in engines }))
        model.measure(options(.import, audio: "talk.wav"), computeUnits: [:], documents: documents)
        #expect(model.keepsScreenOn)
        await model.start()
        let report = try await report()
        BrokenEngine.setPermissions(0o755, in: recordings)
        #expect(model.recordings.first?.state == .importing)
        #expect((report["error"] as? String)?.hasPrefix("not transcribed") == true)
        // With the system's own codes: 640 is fileWriteOutOfSpace.
        #expect((report["error_detail"] as? String)?.contains("NSCocoaErrorDomain Code=640") == true)
        #expect(report["samples"] is [[String: Any]])
        // The room kept for the report is given back.
        let files = try FileManager.default.contentsOfDirectory(atPath: documents.appendingPathComponent("measure").path)
        #expect(files.count == 1)
    }

    /// Fails, with the recordings' folders read-only from then on.
    struct BrokenEngine: AsrEngine {
        let recordings: URL

        func transcribe(_ samples: [Float]) async throws -> AsrResult {
            Self.setPermissions(0o555, in: recordings)
            throw CocoaError(.fileWriteOutOfSpace)
        }

        static func setPermissions(_ permissions: Int, in recordings: URL) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: recordings.path)) ?? [] {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: permissions], ofItemAtPath: recordings.appendingPathComponent(name).path)
            }
        }
    }

    /// Nobody touches the phone during an unattended run; a recording made by hand with
    /// `-Measure YES` is meant to be locked.
    @Test func theScreenStaysOnForAnUnattendedRunOnly() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: library), models: .fake)
        #expect(!model.keepsScreenOn)
        var byHand = MeasureOptions()
        byHand.probe = true
        model.measure(byHand, computeUnits: [:], documents: documents)
        #expect(model.probe != nil && !model.keepsScreenOn)

        let unattended = AppModel(store: RecordingStore(baseDirectory: library), models: .fake)
        unattended.measure(options(.import, audio: "missing.wav"), computeUnits: [:], documents: documents)
        #expect(unattended.keepsScreenOn)
        await unattended.start()
        _ = try await report()
        for _ in 0..<3_000 where unattended.keepsScreenOn { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!unattended.keepsScreenOn)
    }

    /// `-EmptyLibrary YES` removes what is in the run's own library, and nothing else.
    @Test func onlyAFolderInDocumentsIsEmptied() throws {
        let files = FileManager.default
        let outside = base.appendingPathComponent("Outside", isDirectory: true)
        let kept = [
            library.appendingPathComponent("Recordings/1/audio.m4a"), outside.appendingPathComponent("a/note.txt"),
            documents.appendingPathComponent("measure/import-1.json"), documents.appendingPathComponent("talk.wav"),
            documents.appendingPathComponent("crash/b/Recordings/1/audio.m4a"),
        ]
        let removed = [
            documents.appendingPathComponent("crash/a/Recordings/1/audio.m4a"),
            documents.appendingPathComponent("crash/a/.hidden"), documents.appendingPathComponent("crash/a/contexts.json"),
        ]
        for file in kept + removed {
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: file)
        }
        // Links: to outside, to Documents itself, to a folder in it, and to nothing.
        let links = ["link": outside, "self": documents, "near": documents.appendingPathComponent("crash"), "gone": base.appendingPathComponent("no")]
        for (name, target) in links {
            try files.createSymbolicLink(at: documents.appendingPathComponent(name), withDestinationURL: target)
        }
        // Inside the folder that is emptied: the link goes, what it points to stays.
        try files.createSymbolicLink(at: documents.appendingPathComponent("crash/a/out"), withDestinationURL: outside)

        let refused = [
            "", "/", ".", "..", "./", "../Library", "../Outside", "crash/..", "crash/../..", "crash/./a", "crash//a", "crash/",
            library.path, documents.path, documents.appendingPathComponent("crash/a").path,
            "link", "link/a", "self", "self/crash", "near", "near/a", "gone", "talk.wav", "talk.wav/a",
        ]
        for path in refused {
            #expect(throws: MeasureLibrary.Refused.self, "\(path)") {
                try MeasureLibrary.empty(path, in: documents, except: library)
            }
        }
        // The person's library, were it in Documents: itself, what is in it, and what it is in.
        for path in ["crash", "crash/a", "crash/a/Recordings"] {
            #expect(throws: MeasureLibrary.Refused.self, "\(path)") {
                try MeasureLibrary.empty(path, in: documents, except: documents.appendingPathComponent("crash/a"))
            }
        }
        #expect((kept + removed).allSatisfy { files.fileExists(atPath: $0.path) })

        try MeasureLibrary.empty("not-there", in: documents, except: library)
        #expect(!files.fileExists(atPath: documents.appendingPathComponent("not-there").path))
        try MeasureLibrary.empty("crash/a", in: documents, except: library)
        #expect(try files.contentsOfDirectory(atPath: documents.appendingPathComponent("crash/a").path).isEmpty)
        #expect(kept.allSatisfy { files.fileExists(atPath: $0.path) })
    }

    @Test func aLiveRunRecordsStopsAndReportsTheBacklog() async throws {
        let url = try wav("talk.wav", seconds: 6)
        let model = AppModel(
            store: RecordingStore(baseDirectory: library), models: .fake, input: .playing(url, speed: 20))
        model.measure(options(.live, audio: "talk.wav"), computeUnits: [:], documents: documents)
        model.measuringRun?.stallSeconds = 3_600 // a busy machine can stand still for a while
        await model.start()
        let report = try await report()
        #expect(report["error"] == nil)
        #expect(report["run"] as? String == "live")
        #expect(report["state"] as? String == "ready")
        #expect(abs((report["audio_s"] as? Double ?? 0) - 6) < 0.3)
        #expect((report["hyp"] as? String)?.isEmpty == false)
        #expect(report["stop_to_ready_s"] is Double && report["max_backlog_s"] is Double)
        #expect(report["backlog"] is [[String: Any]])
        let events = try #require(report["events"] as? [String: Double])
        #expect(events["stop"] != nil && events["ready"] != nil)
        let samples = try #require(report["samples"] as? [[String: Any]])
        #expect(samples.map { $0["event"] as? String } .first == "start")
        #expect(samples.contains { $0["event"] as? String == "stop" })
        #expect(samples.last?["event"] as? String == "ready")
        #expect(model.active == nil)
    }

    /// `-FinishInterrupted YES` (the kill runs): a recording left by a crash is finished at
    /// launch, as "Afronden" does, with nothing measured unless asked for.
    @Test(.timeLimit(.minutes(10)))
    func finishInterruptedFinishesARecordingLeftByACrashAtLaunch() async throws {
        let store = RecordingStore(baseDirectory: library)
        let recording = try await store.addRecording(title: "Onderbroken")
        let tone: [Float] = (0..<(8 * 16_000)).map { (i: Int) -> Float in
            (i / 16_000) % 2 == 1 ? 0.3 * sin(Float(i) * 0.18) : 0
        }
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).append(tone)
        var options = MeasureOptions()
        options.finishInterrupted = true
        let model = AppModel(store: store, models: .fake)
        model.measure(options, computeUnits: [:], documents: documents)
        #expect(model.probe == nil && model.measuringRun == nil)
        await model.start()
        for _ in 0..<10_000 where model.recording(recording.id)?.state != .ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.recording(recording.id)?.state == .ready)
        #expect(abs((model.recording(recording.id)?.duration ?? 0) - 8) < 0.01)
    }

    @Test func theProbeTicksWhileSomethingRunsAndStopsAfter() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: library), models: .fake)
        let probe = MeasurementProbe(model: model, interval: .milliseconds(20))
        let id = UUID()
        probe.begin(id, kind: .importing)
        probe.note("background")
        // Far more than three ticks take: a busy machine can hold one up for seconds.
        for _ in 0..<3_000 where (probe.track(id)?.samples.filter { $0.event == "tick" }.count ?? 0) < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        probe.end(id, "ready")
        let count = probe.track(id)?.samples.count ?? 0
        try await Task.sleep(for: .milliseconds(100))
        let track = try #require(probe.track(id))
        #expect(track.samples.count == count) // no ticks after the end
        #expect(track.samples.filter { $0.event == "tick" }.count >= 3)
        #expect(track.samples.map(\.event).prefix(2) == ["start", "background"])
        #expect(track.samples.last?.phase == "ready")
        #expect(track.events["background"] != nil && track.outcome == "ready")
        // Its folder doesn't exist: nothing is written.
        #expect(!FileManager.default.fileExists(atPath: model.store.folder(for: id).path))
    }
}
