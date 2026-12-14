import Foundation

/// Mixes the Mac's sound into the microphone's, both 16 kHz mono, for a meeting recording.
///
/// The microphone sets the pace: every microphone chunk comes out mixed with as many samples of
/// the Mac's sound. That sound waits in a small buffer, because the two devices deliver at their
/// own moments and run on their own clocks:
/// - it is mixed in once the buffer holds ``startSamples`` (100 ms);
/// - when it runs short, the rest is silence and it waits for 100 ms again;
/// - beyond ``maxSamples`` (300 ms) the oldest samples go, back to 100 ms. That also takes up the
///   difference between the two clocks over a long meeting.
public struct AudioMixer: Sendable {
    public static let startSamples = 1_600
    public static let maxSamples = 4_800

    private var waiting: [Float] = []
    private var playing = false

    public init() {}

    /// Samples of the Mac's sound waiting to be mixed in.
    public var buffered: Int { waiting.count }

    /// Adds the Mac's sound.
    public mutating func addSystem(_ samples: [Float]) {
        waiting.append(contentsOf: samples)
        if waiting.count > Self.maxSamples {
            waiting.removeFirst(waiting.count - Self.startSamples)
        }
    }

    /// The microphone's chunk with the Mac's sound mixed in, as many samples as `mic`.
    public mutating func mix(_ mic: [Float]) -> [Float] {
        if !playing, waiting.count >= Self.startSamples { playing = true }
        guard playing, !mic.isEmpty else { return mic }
        let n = min(mic.count, waiting.count)
        var out = mic
        for i in 0..<n { out[i] = Self.limit(mic[i] + waiting[i]) }
        waiting.removeFirst(n)
        if n < mic.count { playing = false }
        return out
    }

    /// Forgets the waiting sound (after a pause).
    public mutating func reset() {
        waiting.removeAll(keepingCapacity: true)
        playing = false
    }

    /// Unchanged up to ±0.8, then bends smoothly towards ±1, so a loud moment on both sides
    /// doesn't clip.
    static func limit(_ x: Float) -> Float {
        let knee: Float = 0.8
        let a = abs(x)
        guard a > knee else { return x }
        let bent = knee + (1 - knee) * tanh((a - knee) / (1 - knee))
        return x < 0 ? -bent : bent
    }
}
