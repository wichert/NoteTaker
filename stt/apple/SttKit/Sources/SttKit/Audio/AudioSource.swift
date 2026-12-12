import Foundation

/// 16 kHz mono samples the session host can slice for work items.
public protocol AudioSource: Sendable {
    var sampleCount: Int { get }
    /// Samples in `range`, clamped to the available audio.
    func read(_ range: Range<Int>) throws -> [Float]
}

extension AudioSource {
    public var duration: Double { Double(sampleCount) / 16_000 }
}

public struct InMemoryAudio: AudioSource {
    public let samples: [Float]
    public init(_ samples: [Float]) { self.samples = samples }
    public var sampleCount: Int { samples.count }
    public func read(_ range: Range<Int>) -> [Float] { Array(samples[range.clamped(to: 0..<samples.count)]) }
}

/// A raw little-endian Float32 file (as written by ``AudioDecoder``), memory-mapped: an hour of
/// audio (230 MB) costs no resident memory until it is read.
public final class MappedAudioFile: AudioSource, @unchecked Sendable {
    // Immutable after init, and `Data` reads are thread-safe.
    private let data: Data
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        data = try Data(contentsOf: url, options: .alwaysMapped)
    }

    public var sampleCount: Int { data.count / MemoryLayout<Float>.size }

    public func read(_ range: Range<Int>) -> [Float] {
        let r = range.clamped(to: 0..<sampleCount)
        guard !r.isEmpty else { return [] }
        return data.withUnsafeBytes { raw in
            let floats = raw.bindMemory(to: Float.self)
            return Array(floats[r])
        }
    }
}
