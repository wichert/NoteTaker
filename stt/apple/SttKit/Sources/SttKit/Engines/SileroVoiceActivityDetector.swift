import FluidAudio
import Foundation

/// Silero VAD on Core ML through FluidAudio, 256 ms per probability.
public struct SileroVoiceActivityDetector: VoiceActivityDetector {
    private let manager: VadManager

    /// Loads the model from `baseDirectory/Models/silero-vad-coreml`, downloading it on first use.
    public static func load(
        baseDirectory: URL, progress: ProgressHandler? = nil
    ) async throws -> SileroVoiceActivityDetector {
        let manager = try await VadManager(config: .default, modelDirectory: baseDirectory, progressHandler: progress)
        return SileroVoiceActivityDetector(manager: manager)
    }

    public func makeStream() async -> any VadStream {
        Stream(manager: manager, state: await manager.makeStreamState())
    }

    /// The model's memory (LSTM hidden and cell state, and the last samples heard) is all that
    /// decides the next probabilities; the rest of `VadStreamState` is FluidAudio's own speech
    /// events, which the core doesn't use.
    public func makeStream(restoring state: [Float]) async -> any VadStream {
        var stream = await manager.makeStreamState()
        let shape = VadState.initial()
        let h = shape.hiddenState.count, c = shape.cellState.count, x = shape.context.count
        if state.count == h + c + x {
            stream.modelState = VadState(
                hiddenState: Array(state[0..<h]), cellState: Array(state[h..<(h + c)]),
                context: Array(state[(h + c)...]))
        }
        return Stream(manager: manager, state: stream)
    }

    actor Stream: VadStream {
        let manager: VadManager
        var stream: VadStreamState

        init(manager: VadManager, state: VadStreamState) {
            self.manager = manager
            stream = state
        }

        func probabilities(_ frames: [[Float]]) async throws -> [Float] {
            var out: [Float] = []
            out.reserveCapacity(frames.count)
            for frame in frames {
                let result = try await manager.processStreamingChunk(frame, state: stream)
                stream = result.state
                out.append(result.probability)
            }
            return out
        }

        func state() -> [Float]? {
            stream.modelState.hiddenState + stream.modelState.cellState + stream.modelState.context
        }
    }
}
