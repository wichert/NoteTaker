import CoreML
import FluidAudio
import Foundation

/// Tells speakers apart: voice embeddings for live labels, and who speaks when in a whole
/// recording for the final labels.
public protocol SpeakerEngine: Sendable {
    /// One voice embedding per range of `source` (any fixed length; empty when there is no voice).
    func embed(_ source: any AudioSource, ranges: [Range<Int>]) async throws -> [[Float]]
    /// Who speaks when in `source[0..<end]`. Speaker numbers are the engine's own.
    func diarize(
        _ source: any AudioSource, upTo end: Int, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn]
}

/// pyannote segmentation, WeSpeaker embeddings and VBx clustering on Core ML, through FluidAudio
/// (`OfflineDiarizerManager`). About 22 MB of models in `Models/speaker-diarization-coreml`.
///
/// Calls must not overlap: a session host runs its work items one at a time, and live embeddings
/// (while recording) and a diarization (at the end, or alongside an import) never run together.
public final class FluidSpeakerEngine: SpeakerEngine, @unchecked Sendable {
    private let manager: OfflineDiarizerManager

    private init(manager: OfflineDiarizerManager) {
        self.manager = manager
    }

    /// Loads the models from `modelsDirectory/speaker-diarization-coreml`, downloading them on
    /// first use.
    public static func load(
        modelsDirectory: URL, progress: ProgressHandler? = nil
    ) async throws -> FluidSpeakerEngine {
        #if os(iOS)
        // The Neural Engine, not the GPU (FluidAudio's default is `.all`): an app in the
        // background may not use the GPU, and the final pass may run there (ADR 0011).
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        #else
        let configuration: MLModelConfiguration? = nil
        #endif
        let models = try await OfflineDiarizerModels.load(
            from: modelsDirectory, configuration: configuration, progressHandler: progress)
        let manager = OfflineDiarizerManager(config: .default)
        manager.initialize(models: models)
        return FluidSpeakerEngine(manager: manager)
    }

    /// Whether the models are on disk.
    public static func modelsExist(in modelsDirectory: URL) -> Bool {
        let repo = modelsDirectory.appendingPathComponent(Repo.diarizer.folderName)
        return [
            ModelNames.OfflineDiarizer.segmentationFile, ModelNames.OfflineDiarizer.embeddingFile,
            ModelNames.OfflineDiarizer.pldaRhoFile, ModelNames.OfflineDiarizer.fbankFile,
            ModelNames.OfflineDiarizer.pldaParameters,
        ].allSatisfy { FileManager.default.fileExists(atPath: repo.appendingPathComponent($0).path) }
    }

    public func embed(_ source: any AudioSource, ranges: [Range<Int>]) async throws -> [[Float]] {
        guard !ranges.isEmpty else { return [] }
        let spans = ranges.map { Double($0.lowerBound) / 16_000..<Double($0.upperBound) / 16_000 }
        do {
            return try await manager.embedSpans(audioSource: SampleSource(source), spans: spans)
        } catch OfflineDiarizationError.processingFailed {
            return ranges.map { _ in [] }  // too little audio in a window: no voice
        }
    }

    public func diarize(
        _ source: any AudioSource, upTo end: Int, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        let audio = SampleSource(source, count: min(end, source.sampleCount))
        guard audio.sampleCount >= 16_000 else { return [] }
        let result = try await manager.process(audioSource: audio, audioLoadingSeconds: 0) { done, total in
            progress(Double(done) / Double(max(total, 1)))
        }
        return result.segments.map {
            SpeakerTurn(
                start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds),
                speaker: UInt32($0.speakerId.drop { !$0.isNumber }) ?? 0)
        }
    }
}

/// An ``AudioSource`` as FluidAudio's sample source.
struct SampleSource: AudioSampleSource {
    let source: any AudioSource
    let sampleCount: Int

    init(_ source: any AudioSource, count: Int? = nil) {
        self.source = source
        sampleCount = count ?? source.sampleCount
    }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        let samples = try source.read(offset..<min(offset + count, sampleCount))
        samples.withUnsafeBufferPointer { destination.update(from: $0.baseAddress!, count: samples.count) }
        if samples.count < count {
            (destination + samples.count).update(repeating: 0, count: count - samples.count)
        }
    }
}

/// Speakers for tests: the synthetic voices of `syntheticConversation` (told apart by loudness).
public struct FakeSpeakerEngine: SpeakerEngine {
    public init() {}

    public func embed(_ source: any AudioSource, ranges: [Range<Int>]) async throws -> [[Float]] {
        try ranges.map { fakeEmbedding(samples: try source.read($0)) }
    }

    public func diarize(
        _ source: any AudioSource, upTo end: Int, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        progress(1)
        return fakeDiarization(samples: try source.read(0..<end))
    }
}
