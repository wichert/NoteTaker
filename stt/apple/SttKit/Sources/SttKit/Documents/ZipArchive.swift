import Compression
import Foundation

/// A zip file's entries, read from its central directory (enough for an Office file such as a
/// `.pptx`). Entries are stored (method 0) or deflated (method 8). Zip64 and encrypted entries
/// are refused, and so is anything that doesn't add up.
struct ZipArchive {
    struct Entry: Equatable {
        var name: String
        var method: UInt16
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
    }

    enum Failure: Error, Equatable {
        case notAZip, damaged, zip64, encrypted, unsupportedMethod(UInt16), tooLarge
    }

    /// No entry of an Office document's text comes near this; a larger one is refused rather
    /// than inflated into memory (deflate packs about 1000:1).
    static let maxEntrySize = 16 << 20

    /// The most a reader inflates of one archive, all entries together (see
    /// ``totalSize(_:)``).
    static let maxTotalSize = 64 << 20

    /// The entries' inflated size together.
    /// - Throws: ``Failure/tooLarge`` past ``maxTotalSize``.
    static func totalSize(_ entries: [Entry]) throws -> Int {
        let total = entries.reduce(0) { $0 + max(0, $1.uncompressedSize) }
        guard total <= maxTotalSize else { throw Failure.tooLarge }
        return total
    }

    private let bytes: [UInt8]
    let entries: [Entry]

    init(data: Data) throws {
        bytes = [UInt8](data)
        entries = try Self.centralDirectory(bytes)
    }

    /// The entry's bytes, inflated if it was deflated.
    func data(for entry: Entry) throws -> Data {
        guard try Self.u32(bytes, entry.localHeaderOffset) == 0x0403_4b50 else { throw Failure.damaged }
        let nameLength = Int(try Self.u16(bytes, entry.localHeaderOffset + 26))
        let extraLength = Int(try Self.u16(bytes, entry.localHeaderOffset + 28))
        let start = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard start >= 0, entry.compressedSize >= 0, start + entry.compressedSize <= bytes.count else {
            throw Failure.damaged
        }
        let compressed = bytes[start..<start + entry.compressedSize]
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else { throw Failure.damaged }
            return Data(compressed)
        case 8:
            if entry.uncompressedSize == 0 { return Data() }
            guard entry.uncompressedSize <= Self.maxEntrySize else { throw Failure.tooLarge }
            guard !compressed.isEmpty else { throw Failure.damaged }
            var out = [UInt8](repeating: 0, count: entry.uncompressedSize)
            let written = compressed.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    // COMPRESSION_ZLIB is raw DEFLATE (RFC 1951), as zip stores it.
                    compression_decode_buffer(
                        dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == entry.uncompressedSize else { throw Failure.damaged }
            return Data(out)
        default:
            throw Failure.unsupportedMethod(entry.method)
        }
    }

    // MARK: - Reading the directory

    private static func centralDirectory(_ b: [UInt8]) throws -> [Entry] {
        // The end of central directory record: 22 bytes plus a comment of at most 64 KB.
        guard b.count >= 22 else { throw Failure.notAZip }
        let lowest = max(0, b.count - 22 - 0xFFFF)
        var eocd: Int?
        var i = b.count - 22
        while i >= lowest {
            if b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 0x05, b[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard let eocd else { throw Failure.notAZip }
        let count = try u16(b, eocd + 10)
        let size = try u32(b, eocd + 12)
        let offset = try u32(b, eocd + 16)
        if count == 0xFFFF || size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF { throw Failure.zip64 }
        guard Int(offset) + Int(size) <= eocd else { throw Failure.damaged }

        var entries: [Entry] = []
        var p = Int(offset)
        for _ in 0..<Int(count) {
            guard try u32(b, p) == 0x0201_4b50 else { throw Failure.damaged }
            let flags = try u16(b, p + 8)
            let method = try u16(b, p + 10)
            let compressed = try u32(b, p + 20)
            let uncompressed = try u32(b, p + 24)
            let nameLength = Int(try u16(b, p + 28))
            let extraLength = Int(try u16(b, p + 30))
            let commentLength = Int(try u16(b, p + 32))
            let local = try u32(b, p + 42)
            if flags & 1 != 0 { throw Failure.encrypted }
            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || local == 0xFFFF_FFFF {
                throw Failure.zip64
            }
            guard p + 46 + nameLength <= b.count else { throw Failure.damaged }
            let nameBytes = b[p + 46..<p + 46 + nameLength]
            // Bit 11: the name is UTF-8; else it is CP437, which agrees with ASCII.
            let name = String(bytes: nameBytes, encoding: .utf8)
                ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            entries.append(Entry(
                name: name, method: method, compressedSize: Int(compressed),
                uncompressedSize: Int(uncompressed), localHeaderOffset: Int(local)))
            p += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    private static func u16(_ b: [UInt8], _ at: Int) throws -> UInt16 {
        guard at >= 0, at + 2 <= b.count else { throw Failure.damaged }
        return UInt16(b[at]) | UInt16(b[at + 1]) << 8
    }

    private static func u32(_ b: [UInt8], _ at: Int) throws -> UInt32 {
        guard at >= 0, at + 4 <= b.count else { throw Failure.damaged }
        return UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }
}
