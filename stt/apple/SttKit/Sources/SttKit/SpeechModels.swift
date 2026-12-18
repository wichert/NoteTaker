import CoreML
import FluidAudio
import Foundation

/// The engines a recording is transcribed with.
public struct Engines: Sendable {
    public let asr: any AsrEngine
    public let vad: any VoiceActivityDetector
    /// Without one, transcripts have no speakers.
    public let speakers: (any SpeakerEngine)?

    public init(asr: any AsrEngine, vad: any VoiceActivityDetector, speakers: (any SpeakerEngine)? = nil) {
        self.asr = asr
        self.vad = vad
        self.speakers = speakers
    }

    /// Placeholder engines for tests and previews.
    public static let fake = Engines(
        asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector(), speakers: FakeSpeakerEngine())
}

/// Downloads (once), caches and loads the speech models, all Core ML: Parakeet v3, Silero VAD and
/// the speaker models (pyannote segmentation, WeSpeaker).
///
/// Layout: `<base>/Models/<FluidAudio repo folder>/…`, so models can be checked and removed per repo.
public actor SpeechModels {
    public enum Stage: Sendable, Equatable {
        case downloading
        /// The models are prepared for this Mac's Neural Engine (first launch only, can take a minute).
        case preparing
    }

    public struct Progress: Sendable, Equatable {
        public var fraction: Double
        public var stage: Stage

        public init(fraction: Double, stage: Stage) {
            self.fraction = fraction
            self.stage = stage
        }
    }

    public nonisolated let baseDirectory: URL
    /// Where the recognizer's encoder runs: nil is the Neural Engine (`.cpuAndNeuralEngine`, as
    /// everything else). `.cpuAndGPU` is for measurements only (ADR 0011): an app in the
    /// background may not use the GPU.
    public nonisolated let encoderComputeUnits: MLComputeUnits?
    private var loaded: Engines?
    private var loading: Task<Engines, Error>?

    /// `~/Library/Application Support/Note Taker`.
    public static var defaultBaseDirectory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("Note Taker", isDirectory: true)
    }

    public init(baseDirectory: URL = SpeechModels.defaultBaseDirectory, encoderComputeUnits: MLComputeUnits? = nil) {
        self.baseDirectory = baseDirectory
        self.encoderComputeUnits = encoderComputeUnits
    }

    /// What each model runs on, as these engines ask Core ML for it (for measurement reports).
    public nonisolated var computeUnits: [String: String] {
        #if os(iOS)
        let speakers: MLComputeUnits = .cpuAndNeuralEngine
        #else
        let speakers: MLComputeUnits = .all // FluidAudio's default
        #endif
        return [
            "asr_preprocessor": Self.name(.cpuOnly),
            "asr_encoder": Self.name(encoderComputeUnits ?? .cpuAndNeuralEngine),
            "asr_decoder_joint": Self.name(.cpuAndNeuralEngine),
            "vad": Self.name(.cpuAndNeuralEngine),
            "speakers": Self.name(speakers),
            // ParakeetScorer: Accelerate on the compiled models' weights, Core ML if they can't be read.
            "word_list_scorer": "accelerate",
        ]
    }

    /// `cpuAndNeuralEngine`, as the Swift name.
    public static func name(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuOnly: "cpuOnly"
        case .cpuAndGPU: "cpuAndGPU"
        case .cpuAndNeuralEngine: "cpuAndNeuralEngine"
        case .all: "all"
        @unknown default: "unknown(\(units.rawValue))"
        }
    }

    public nonisolated var modelsDirectory: URL { baseDirectory.appendingPathComponent("Models", isDirectory: true) }
    nonisolated var asrDirectory: URL { modelsDirectory.appendingPathComponent(Repo.parakeetV3.folderName) }
    nonisolated var vadModelURL: URL {
        modelsDirectory.appendingPathComponent(Repo.vad.folderName).appendingPathComponent(ModelNames.VAD.sileroVadFile)
    }

    /// Whether everything is on disk, so loading needs no internet.
    public nonisolated var isDownloaded: Bool {
        AsrModels.modelsExist(at: asrDirectory, version: .v3)
            && FileManager.default.fileExists(atPath: vadModelURL.path)
            && FluidSpeakerEngine.modelsExist(in: modelsDirectory)
    }

    /// Bytes the models take on disk.
    public nonisolated func diskUsage() -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey]
        guard let files = FileManager.default.enumerator(at: modelsDirectory, includingPropertiesForKeys: Array(keys))
        else { return 0 }
        return files.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: keys).totalFileAllocatedSize } }
            .reduce(0) { $0 + Int64($1) }
    }

    /// Downloads what is missing and loads the engines. Concurrent callers share one load.
    public func load(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> Engines {
        if let loaded { return loaded }
        if let loading { return try await loading.value }
        let base = baseDirectory, asrDir = asrDirectory, modelsDir = modelsDirectory, encoder = encoderComputeUnits
        let task = Task<Engines, Error> {
            try FileManager.default.createDirectory(at: base.appendingPathComponent("Models"), withIntermediateDirectories: true)
            #if os(iOS)
            // They can be downloaded again, so they stay out of the iPhone's backups (Apple's
            // storage rules); the recordings next to them are backed up.
            var models = base.appendingPathComponent("Models", isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? models.setResourceValues(values)
            #endif
            // VAD is ~2 MB, speakers ~22 MB, the recognizer ~0.5 GB: weigh the progress accordingly.
            let vad = try await SileroVoiceActivityDetector.load(baseDirectory: base) { p in
                progress(Progress(fraction: 0.005 * p.fractionCompleted, stage: .downloading))
            }
            let speakers = try await FluidSpeakerEngine.load(modelsDirectory: modelsDir) { p in
                let stage: Stage = if case .compiling = p.phase { .preparing } else { .downloading }
                progress(Progress(fraction: 0.005 + 0.045 * p.fractionCompleted, stage: stage))
            }
            let asr = try await ParakeetAsrEngine.load(modelsDirectory: asrDir, encoderComputeUnits: encoder) { p in
                let stage: Stage = if case .compiling = p.phase { .preparing } else { .downloading }
                progress(Progress(fraction: 0.05 + 0.95 * p.fractionCompleted, stage: stage))
            }
            progress(Progress(fraction: 1, stage: .preparing))
            return Engines(asr: asr, vad: vad, speakers: speakers)
        }
        loading = task
        do {
            let engines = try await task.value
            loaded = engines
            loading = nil
            return engines
        } catch {
            loading = nil
            throw error
        }
    }

    /// Deletes the downloaded models; they are downloaded again on next use.
    public func remove() throws {
        loaded = nil
        if FileManager.default.fileExists(atPath: modelsDirectory.path) {
            try FileManager.default.removeItem(at: modelsDirectory)
        }
    }
}
