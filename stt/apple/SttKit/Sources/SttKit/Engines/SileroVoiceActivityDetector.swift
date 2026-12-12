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

    actor Stream: VadStream {
        let manager: VadManager
        var state: VadStreamState

        init(manager: VadManager, state: VadStreamState) {
            self.manager = manager
            self.state = state
        }

        func probabilities(_ frames: [[Float]]) async throws -> [Float] {
            var out: [Float] = []
            out.reserveCapacity(frames.count)
            for frame in frames {
                let result = try await manager.processStreamingChunk(frame, state: state)
                state = result.state
                out.append(result.probability)
            }
            return out
        }
    }
}
