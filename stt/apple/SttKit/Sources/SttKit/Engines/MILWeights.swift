import Accelerate
import Foundation

/// The fp16 constants of a compiled Core ML model (`.mlmodelc`), read by name: `model.mil` names
/// each constant with its shape and its offset in `weights/weight.bin`.
struct MILWeights {
    private let mil: String
    private let blob: Data

    enum LoadError: Error { case missing(String), badBlob(String) }

    init(compiledModel url: URL) throws {
        mil = try String(contentsOf: url.appendingPathComponent("model.mil"), encoding: .utf8)
        blob = try Data(contentsOf: url.appendingPathComponent("weights/weight.bin"), options: .mappedIfSafe)
    }

    /// The constant `name` as floats, with its shape.
    func tensor(_ name: String) throws -> (shape: [Int], values: [Float]) {
        // tensor<fp16, [640, 1024]> NAME = const()[...BLOBFILE(... offset = tensor<uint64, []>(64)))];
        let pattern = #"tensor<fp16, \[([0-9, ]+)\]> "# + NSRegularExpression.escapedPattern(for: name)
            + #" = const\(\)[^\n]*?offset = tensor<uint64, \[\]>\(([0-9]+)\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        guard let m = regex.firstMatch(in: mil, range: NSRange(mil.startIndex..., in: mil)),
            let shapeRange = Range(m.range(at: 1), in: mil), let offsetRange = Range(m.range(at: 2), in: mil),
            let offset = Int(mil[offsetRange])
        else { throw LoadError.missing(name) }
        let shape = mil[shapeRange].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return (shape, try float16(metadataAt: offset, count: shape.reduce(1, *), name: name))
    }

    /// A blob: at `offset` a 64-byte header (sentinel 0xDEADBEEF, data type, size in bytes,
    /// offset of the data), then fp16 values.
    private func float16(metadataAt offset: Int, count: Int, name: String) throws -> [Float] {
        guard offset + 24 <= blob.count else { throw LoadError.badBlob(name) }
        let (sentinel, size, dataOffset) = blob.withUnsafeBytes { raw in
            (
                raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self),
                Int(raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)),
                Int(raw.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self))
            )
        }
        guard sentinel == 0xDEAD_BEEF, size == count * 2, dataOffset + size <= blob.count else {
            throw LoadError.badBlob(name)
        }
        var out = [Float](repeating: 0, count: count)
        blob.withUnsafeBytes { raw in
            let half = UnsafeMutableRawPointer(mutating: raw.baseAddress!.advanced(by: dataOffset))
            out.withUnsafeMutableBufferPointer { dst in
                var src = vImage_Buffer(data: half, height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
                var dest = vImage_Buffer(
                    data: dst.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                vImageConvert_Planar16FtoPlanarF(&src, &dest, 0)
            }
        }
        return out
    }
}

/// `values` (rows × columns, row-major) transposed: columns × rows.
func transposed(_ values: [Float], rows: Int, columns: Int) -> [Float] {
    var out = [Float](repeating: 0, count: values.count)
    vDSP_mtrans(values, 1, &out, 1, vDSP_Length(columns), vDSP_Length(rows))
    return out
}

/// y = x · w + bias for each row: `x` is rows × inputs, `w` inputs × outputs (both row-major),
/// `y` rows × outputs.
func affine(
    _ x: UnsafePointer<Float>, rows: Int, inputs: Int, _ w: [Float], outputs: Int, bias: [Float],
    into y: UnsafeMutablePointer<Float>
) {
    vDSP_mmul(x, 1, w, 1, y, 1, vDSP_Length(rows), vDSP_Length(outputs), vDSP_Length(inputs))
    for r in 0..<rows {
        vDSP_vadd(y + r * outputs, 1, bias, 1, y + r * outputs, 1, vDSP_Length(outputs))
    }
}
