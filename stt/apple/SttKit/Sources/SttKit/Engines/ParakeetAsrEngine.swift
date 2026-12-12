import FluidAudio
import Foundation

/// Parakeet TDT 0.6B v3 on Core ML (Neural Engine) through FluidAudio.
public actor ParakeetAsrEngine: AsrEngine {
    private let asr: AsrManager
    private let decoderLayers: Int

    private init(asr: AsrManager, decoderLayers: Int) {
        self.asr = asr
        self.decoderLayers = decoderLayers
    }

    /// Downloads the models on first use and loads them.
    /// - Parameter modelsDirectory: FluidAudio stores the models in the *parent* of this directory.
    public static func load(modelsDirectory: URL) async throws -> ParakeetAsrEngine {
        let models = try await AsrModels.downloadAndLoad(to: modelsDirectory, version: .v3)
        let asr = AsrManager(config: .default)
        try await asr.loadModels(models)
        let engine = ParakeetAsrEngine(asr: asr, decoderLayers: await asr.decoderLayerCount)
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
}
