import Foundation

/// A voice activity detector the session host runs `RunVad` work items on.
public protocol VoiceActivityDetector: Sendable {
    /// A detector state for one recording. Frames must be fed in order.
    func makeStream() async -> any VadStream
}

public protocol VadStream: Sendable {
    /// One speech probability (0...1) per frame of 16 kHz samples.
    func probabilities(_ frames: [[Float]]) async throws -> [Float]
}

/// Says "speech" wherever the signal is louder than -40 dBFS. For tests and synthetic audio.
public struct FakeVoiceActivityDetector: VoiceActivityDetector {
    public init() {}
    public func makeStream() async -> any VadStream { Stream() }

    struct Stream: VadStream {
        func probabilities(_ frames: [[Float]]) async throws -> [Float] {
            frames.map { frame in
                let energy = frame.reduce(0) { $0 + $1 * $1 } / Float(max(frame.count, 1))
                return energy.squareRoot() > 0.01 ? 0.9 : 0.05
            }
        }
    }
}
