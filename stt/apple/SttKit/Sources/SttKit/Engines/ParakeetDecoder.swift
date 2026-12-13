import Accelerate
import Foundation

/// Parakeet v3's prediction network (decoder) with Accelerate, for scoring word-list candidates:
/// a token embedding and two LSTM layers, read from the compiled `Decoder.mlmodelc`. A Core ML
/// call per token costs about 0.7 ms and reads all weights for one token; this steps every
/// sequence of a scoring job together.
struct ParakeetDecoder: Sendable {
    let width: Int
    private let embedding: [Float]  // tokens × width
    private let tokens: Int
    private let layers: [Layer]

    /// One LSTM layer. Gates in Core ML's order: input, forget, output, cell.
    fileprivate struct Layer: Sendable {
        /// The input and hidden weights, transposed and stacked: (inputs + width) × 4·width, so
        /// the gates are [x | h] · weight + bias.
        var weight: [Float]
        var bias: [Float]  // 4·width
        var inputs: Int
    }

    init(compiledModel url: URL) throws {
        let weights = try MILWeights(compiledModel: url)
        let embed = try weights.tensor("module_prediction_embed_weight_to_fp16")
        guard embed.shape.count == 2 else { throw MILWeights.LoadError.badBlob("embedding") }
        let w = embed.shape[1]
        tokens = embed.shape[0]
        width = w
        embedding = embed.values
        // layer 0: concat_1 (input), concat_2 (hidden), concat_0 (bias); layer 1: concat_4, _5, _3
        layers = try [(1, 2, 0), (4, 5, 3)].map { ih, hh, b in
            let input = try weights.tensor("concat_\(ih)_to_fp16")
            let hidden = try weights.tensor("concat_\(hh)_to_fp16")
            let bias = try weights.tensor("concat_\(b)_to_fp16")
            guard input.shape.count == 2, input.shape[0] == 4 * w, hidden.shape == [4 * w, w],
                bias.values.count == 4 * w
            else { throw MILWeights.LoadError.badBlob("lstm shapes") }
            let weight =
                transposed(input.values, rows: 4 * w, columns: input.shape[1])
                + transposed(hidden.values, rows: 4 * w, columns: w)
            return Layer(weight: weight, bias: bias.values, inputs: input.shape[1])
        }
    }

    /// The outputs (the last layer's h, which goes into the joint) after each token sequence:
    /// for every sequence, the output after the start token (blank) and its first k tokens, for
    /// k = 0…count. Shared prefixes are computed once, and every node at the same depth steps in
    /// one batch, so each weight is read once per depth.
    func outputs(after sequences: [[Int]], start: Int) -> [[[Float]]] {
        let w = width
        guard !sequences.isEmpty else { return [] }
        // A trie of start + sequence: node 0 is the start token; paths[i][k] is the node after k tokens.
        var parent = [-1], token = [start % tokens], depth = [0]
        var children: [[Int: Int]] = [[:]]
        var paths: [[Int]] = []
        for sequence in sequences {
            var node = 0, path = [0]
            for t in sequence {
                if let child = children[node][t] {
                    node = child
                } else {
                    let child = parent.count
                    parent.append(node)
                    token.append(t % tokens)
                    depth.append(depth[node] + 1)
                    children.append([:])
                    children[node][t] = child
                    node = child
                }
                path.append(node)
            }
            paths.append(path)
        }
        let count = parent.count
        var h = layers.map { _ in [Float](repeating: 0, count: count * w) }
        var c = layers.map { _ in [Float](repeating: 0, count: count * w) }
        let levels = Dictionary(grouping: 0..<count) { depth[$0] }
        for d in 0...(depth.max() ?? 0) {
            guard let nodes = levels[d] else { continue }
            let b = nodes.count
            var x = [Float](repeating: 0, count: b * w)
            var hIn = layers.map { _ in [Float](repeating: 0, count: b * w) }
            var cIn = layers.map { _ in [Float](repeating: 0, count: b * w) }
            for (r, node) in nodes.enumerated() {
                x.replaceSubrange(r * w..<(r + 1) * w, with: embedding[token[node] * w..<(token[node] + 1) * w])
                if parent[node] >= 0 {
                    let p = parent[node]
                    for l in layers.indices {
                        hIn[l].replaceSubrange(r * w..<(r + 1) * w, with: h[l][p * w..<(p + 1) * w])
                        cIn[l].replaceSubrange(r * w..<(r + 1) * w, with: c[l][p * w..<(p + 1) * w])
                    }
                }
            }
            for (l, layer) in layers.enumerated() {
                let (hOut, cOut) = layer.step(x: x, h: hIn[l], c: cIn[l], batch: b, width: w)
                for (r, node) in nodes.enumerated() {
                    h[l].replaceSubrange(node * w..<(node + 1) * w, with: hOut[r * w..<(r + 1) * w])
                    c[l].replaceSubrange(node * w..<(node + 1) * w, with: cOut[r * w..<(r + 1) * w])
                }
                x = hOut
            }
        }
        let last = layers.count - 1
        return paths.map { path in path.map { node in Array(h[last][node * w..<(node + 1) * w]) } }
    }
}

extension ParakeetDecoder.Layer {
    /// One step for `batch` states at once: gates = [x | h] · weight + bias, then the LSTM cell.
    func step(x: [Float], h: [Float], c: [Float], batch: Int, width w: Int) -> (h: [Float], c: [Float]) {
        let wide = inputs + w
        var xh = [Float](repeating: 0, count: batch * wide)
        for r in 0..<batch {
            xh.replaceSubrange(r * wide..<(r * wide + inputs), with: x[r * inputs..<(r + 1) * inputs])
            xh.replaceSubrange((r * wide + inputs)..<((r + 1) * wide), with: h[r * w..<(r + 1) * w])
        }
        var gates = [Float](repeating: 0, count: batch * 4 * w)
        gates.withUnsafeMutableBufferPointer { g in
            affine(xh, rows: batch, inputs: wide, weight, outputs: 4 * w, bias: bias, into: g.baseAddress!)
        }
        // Per row the gates are [input | forget | output | cell], each `w` wide: sigmoid on the
        // first three, tanh on the last.
        let n = batch * w
        var i = [Float](repeating: 0, count: n), f = i, o = i, z = i
        for r in 0..<batch {
            let g = r * 4 * w, d = r * w
            i.replaceSubrange(d..<(d + w), with: gates[g..<(g + w)])
            f.replaceSubrange(d..<(d + w), with: gates[(g + w)..<(g + 2 * w)])
            o.replaceSubrange(d..<(d + w), with: gates[(g + 2 * w)..<(g + 3 * w)])
            z.replaceSubrange(d..<(d + w), with: gates[(g + 3 * w)..<(g + 4 * w)])
        }
        var size = Int32(n)
        func sigmoid(_ v: inout [Float]) {
            var minusOne: Float = -1, one: Float = 1
            vDSP_vsmul(v, 1, &minusOne, &v, 1, vDSP_Length(n))
            vvexpf(&v, v, &size)
            vDSP_vsadd(v, 1, &one, &v, 1, vDSP_Length(n))
            vvrecf(&v, v, &size)
        }
        sigmoid(&i)
        sigmoid(&f)
        sigmoid(&o)
        vvtanhf(&z, z, &size)
        // c' = f·c + i·z, h' = o·tanh(c')
        var cOut = [Float](repeating: 0, count: n)
        vDSP_vmma(f, 1, c, 1, i, 1, z, 1, &cOut, 1, vDSP_Length(n))
        var hOut = [Float](repeating: 0, count: n)
        vvtanhf(&hOut, cOut, &size)
        vDSP_vmul(hOut, 1, o, 1, &hOut, 1, vDSP_Length(n))
        return (hOut, cOut)
    }
}
