import Foundation

/// A raw little-endian Float32 file that grows while recording (`audio-16k.f32`, 16 kHz mono).
///
/// Every append goes straight to the file, so a crash or a forced quit keeps everything written
/// before it. Readers see the samples appended so far, which is how transcription keeps up with a
/// recording in progress.
public final class AppendableAudioFile: AudioSource, @unchecked Sendable {
    public let url: URL
    // `lock` guards `writer` and `count`; reads use pread, which keeps no file position.
    private let lock = NSLock()
    private let writer: FileHandle
    private let reader: FileHandle
    private var count: Int

    /// Opens `url` for appending, creating it if needed. A half-written last sample (a crash in the
    /// middle of a write) is cut off.
    public init(url: URL) throws {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }
        writer = try FileHandle(forWritingTo: url)
        let size = try writer.seekToEnd()
        let whole = size / 4 * 4
        if whole != size {
            try writer.truncate(atOffset: whole)
        }
        count = Int(whole / 4)
        reader = try FileHandle(forReadingFrom: url)
    }

    deinit {
        try? writer.close()
        try? reader.close()
    }

    public var sampleCount: Int { lock.withLock { count } }

    public func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        try lock.withLock {
            do {
                try samples.withUnsafeBytes { try writer.write(contentsOf: $0) }
            } catch {
                // Part of the chunk may be in the file (a full disk): cut it off, so the samples
                // stay aligned and the file ends where `count` says.
                try? writer.truncate(atOffset: UInt64(count) * 4)
                throw error
            }
            count += samples.count
        }
    }

    /// Pushes what was appended so far to the disk (fsync), so a power cut keeps it. The caller
    /// orders this before writing anything that refers to these samples (a journal checkpoint).
    public func synchronize() throws {
        try lock.withLock {
            if fsync(writer.fileDescriptor) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    /// Cuts the file back to `samples` (used to drop audio that a resumed session will not use).
    public func truncate(to samples: Int) throws {
        try lock.withLock {
            guard samples < count else { return }
            try writer.truncate(atOffset: UInt64(samples) * 4)
            count = samples
        }
    }

    public func read(_ range: Range<Int>) throws -> [Float] {
        let r = range.clamped(to: 0..<sampleCount)
        guard !r.isEmpty else { return [] }
        var out = [Float](repeating: 0, count: r.count)
        let wanted = r.count * 4
        var done = 0
        try out.withUnsafeMutableBytes { buffer in
            while done < wanted {
                let n = pread(reader.fileDescriptor, buffer.baseAddress! + done, wanted - done, off_t(r.lowerBound * 4 + done))
                if n < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                if n == 0 { break }
                done += n
            }
        }
        return done == wanted ? out : Array(out[..<(done / 4)])
    }
}
