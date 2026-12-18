import CoreML
import FluidAudio
import Foundation

/// Parakeet TDT 0.6B v3 on Core ML (Neural Engine) through FluidAudio.
public actor ParakeetAsrEngine: AsrEngine {
    private let asr: AsrManager
    private let decoderLayers: Int
    private let scorer: ParakeetScorer?
    /// The model's token pieces by id (a leading space starts a word), for the word-list search.
    public nonisolated let pieces: [String]

    private init(asr: AsrManager, decoderLayers: Int, models: AsrModels, modelDirectory: URL?) {
        self.asr = asr
        self.decoderLayers = decoderLayers
        scorer = ParakeetScorer(models: models, modelDirectory: modelDirectory)
        let count = (models.vocabulary.keys.max() ?? -1) + 1
        pieces = (0..<count).map { models.vocabulary[$0] ?? "" }
    }

    /// Downloads the models on first use and loads them.
    /// - Parameter modelsDirectory: the repo folder (`…/Models/parakeet-tdt-0.6b-v3-coreml`); FluidAudio
    ///   resolves it against its parent.
    /// - Parameter encoderComputeUnits: where the encoder runs; nil is FluidAudio's default, the
    ///   Neural Engine (`.cpuAndGPU` only for measurements, see ``SpeechModels/encoderComputeUnits``).
    public static func load(
        modelsDirectory: URL, encoderComputeUnits: MLComputeUnits? = nil, progress: ProgressHandler? = nil
    ) async throws -> ParakeetAsrEngine {
        // What `AsrModels.downloadAndLoad` does, keeping the folder: the word-list scorer reads the
        // joint's weights from it.
        let folder = try await AsrModels.download(
            to: modelsDirectory, version: .v3, encoderComputeUnits: encoderComputeUnits, progressHandler: progress)
        let models = try await AsrModels.load(
            from: folder, version: .v3, encoderComputeUnits: encoderComputeUnits, progressHandler: progress)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let engine = ParakeetAsrEngine(
            asr: asr, decoderLayers: await asr.decoderLayerCount, models: models, modelDirectory: folder)
        _ = try await engine.transcribe([Float](repeating: 0, count: 16_000)) // compile the Core ML models
        return engine
    }

    public func transcribe(_ samples: [Float]) async throws -> AsrResult {
        var state = TdtDecoderState.make(decoderLayers: decoderLayers)
        let result = try await asr.transcribe(samples, decoderState: &state)
        let tokens = (result.tokenTimings ?? []).map {
            Token(text: $0.token, start: $0.startTime, end: $0.endTime, confidence: $0.confidence)
        }
        return AsrResult(kind: .sentencePiece, tokens: tokens)
    }

    public nonisolated var tokenPieces: [String] { pieces }

    public func score(_ job: ScoreJob, audio: [Float]) throws -> [[SequenceScores]] {
        guard let scorer else { return [] }
        let encoded = try scorer.encodeForScoring(audio)
        let frame = ParakeetScorer.samplesPerFrame
        let origin = Int(job.audio.startSample)
        let candidates = job.candidates.map { candidate in
            let from = (Int(candidate.startSample) - origin) / frame
            let to = (Int(candidate.endSample) - origin + frame - 1) / frame
            return ParakeetScorer.Candidate(
                frames: max(0, from)..<max(from, to), context: candidate.context.map(Int.init),
                sequences: candidate.sequences.map { $0.map(Int.init) })
        }
        // No term worth scoring: no answer, and the core keeps what was written.
        return try scorer.lattices(encoded, candidates).map { lattices in
            lattices.map { frames in
                SequenceScores(emit: frames.flatMap { $0.map(\.emit) }, blank: frames.flatMap { $0.map(\.blank) })
            }
        }
    }
}
