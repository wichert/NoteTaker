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

/// A raw little-endian Float32 file (as written by ``AudioDecoder``), read piece by piece: an hour
/// of audio (230 MB) takes no memory until it is read. Not memory-mapped: on an iPhone an app's
/// address space can be too full for a whole recording (ENOMEM, `docs/release/base-iphone.md`).
public final class RawAudioFile: AudioSource, @unchecked Sendable {
    // Immutable after init, and reads keep no file position.
    private let file: FileHandle
    public let sampleCount: Int
    public let url: URL

    public init(url: URL) throws {
        self.url = url
        file = try FileHandle(forReadingFrom: url)
        sampleCount = Int(try file.seekToEnd()) / MemoryLayout<Float>.size
    }

    deinit { try? file.close() }

    public func read(_ range: Range<Int>) throws -> [Float] {
        try file.samples(in: range.clamped(to: 0..<sampleCount))
    }
}

extension FileHandle {
    /// The Float32 samples in `range`, with pread: no file position, so any thread may read. Fewer
    /// when the file ends before.
    func samples(in range: Range<Int>) throws -> [Float] {
        guard !range.isEmpty else { return [] }
        var out = [Float](repeating: 0, count: range.count)
        let wanted = range.count * 4
        var done = 0
        try out.withUnsafeMutableBytes { buffer in
            while done < wanted {
                let n = pread(fileDescriptor, buffer.baseAddress! + done, wanted - done, off_t(range.lowerBound * 4 + done))
                if n < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if n == 0 { break }
                done += n
            }
        }
        return done == wanted ? out : Array(out[..<(done / 4)])
    }
}
