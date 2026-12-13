import Accelerate
import Foundation

/// Parakeet v3's joint network as plain matrix products (Accelerate), for scoring word-list
/// candidates (ADR 0003). Core ML takes one encoder frame and one decoder state per call; scoring
/// needs every frame × decoder state of a candidate, which here is one matrix product.
///
/// The joint (`JointDecisionv3.mlmodelc`): `relu(enc · Wₑᵀ + bₑ + dec · Wₚᵀ + bₚ) · Wₒᵀ + bₒ`,
/// of which the first `vocabularySize` outputs are token logits (the rest are durations). The
/// weights are read from the compiled model's `weight.bin` (fp16), at the offsets its `model.mil`
/// gives. Unlike the Core ML model, which returns the top 64, this gives exact log-probabilities
/// over all tokens.
struct ParakeetJoint: Sendable {
    let encoderWidth: Int
    let decoderWidth: Int
    let hiddenWidth: Int
    /// Tokens including blank (8193 for v3).
    let vocabularySize: Int
    // Transposed from the model's (outputs × inputs), so each product is x · w.
    private let encoderWeight: [Float]  // encoder × hidden
    private let encoderBias: [Float]
    private let decoderWeight: [Float]  // decoder × hidden
    private let decoderBias: [Float]
    private let outputWeight: [Float]  // hidden × vocabulary (token rows only)
    private let outputBias: [Float]

    /// Rows of the big product at a time: bounds memory (rows × vocabulary floats).
    private static let block = 512

    /// Reads the weights of a compiled `JointDecisionv3.mlmodelc`.
    init(compiledModel url: URL, vocabularySize: Int = 8193) throws {
        let weights = try MILWeights(compiledModel: url)
        let tensor = weights.tensor
        let enc = try tensor("joint_module_enc_weight_to_fp16")
        let encBias = try tensor("joint_module_enc_bias_to_fp16")
        let pred = try tensor("joint_module_pred_weight_to_fp16")
        let predBias = try tensor("joint_module_pred_bias_to_fp16")
        let out = try tensor("joint_module_joint_net_2_weight_to_fp16")
        let outBias = try tensor("joint_module_joint_net_2_bias_to_fp16")
        guard enc.shape.count == 2, pred.shape.count == 2, out.shape.count == 2,
            pred.shape[0] == enc.shape[0], out.shape[1] == enc.shape[0], out.shape[0] >= vocabularySize,
            encBias.values.count == enc.shape[0], predBias.values.count == pred.shape[0],
            outBias.values.count == out.shape[0]
        else { throw MILWeights.LoadError.badBlob("joint shapes") }
        hiddenWidth = enc.shape[0]
        encoderWidth = enc.shape[1]
        decoderWidth = pred.shape[1]
        self.vocabularySize = vocabularySize
        encoderWeight = transposed(enc.values, rows: enc.shape[0], columns: enc.shape[1])
        encoderBias = encBias.values
        decoderWeight = transposed(pred.values, rows: pred.shape[0], columns: pred.shape[1])
        decoderBias = predBias.values
        outputWeight = transposed(
            Array(out.values[0..<(vocabularySize * hiddenWidth)]), rows: vocabularySize, columns: hiddenWidth)
        outputBias = Array(outBias.values[0..<vocabularySize])
    }

    /// The encoder half of the joint for each frame (`frames` × encoderWidth, row-major):
    /// frames × hiddenWidth. Computed once per job.
    func projectEncoder(_ frames: [Float], count: Int) -> [Float] {
        project(frames, rows: count, inputs: encoderWidth, weight: encoderWeight, bias: encoderBias)
    }

    /// The decoder half for each state (`count` × decoderWidth): count × hiddenWidth.
    func projectDecoder(_ states: [Float], count: Int) -> [Float] {
        project(states, rows: count, inputs: decoderWidth, weight: decoderWeight, bias: decoderBias)
    }

    private func project(_ x: [Float], rows: Int, inputs: Int, weight: [Float], bias: [Float]) -> [Float] {
        guard rows > 0 else { return [] }
        var y = [Float](repeating: 0, count: rows * hiddenWidth)
        y.withUnsafeMutableBufferPointer { yp in
            affine(x, rows: rows, inputs: inputs, weight, outputs: hiddenWidth, bias: bias, into: yp.baseAddress!)
        }
        return y
    }

    /// Visits every pair (decoder state s, frame t), state-major, as `visit(s, t, logProb, rank)`:
    /// `logProb(token)` is the token's log-probability over the whole vocabulary, `rank(token)`
    /// how many tokens score higher. `encoder` and `decoder` are projected halves (see
    /// `projectEncoder` and `projectDecoder`).
    func logProbs(
        encoder: [Float], frames: Int, decoder: [Float], states: Int,
        visit: (_ state: Int, _ frame: Int, _ logProb: (Int) -> Float, _ rank: (Int) -> Int) -> Void
    ) {
        guard frames > 0, states > 0 else { return }
        let h = hiddenWidth, v = vocabularySize
        let pairs = frames * states
        var hidden = [Float](repeating: 0, count: min(pairs, Self.block) * h)
        var logits = [Float](repeating: 0, count: min(pairs, Self.block) * v)
        var scratch = [Float](repeating: 0, count: v)
        var first = 0
        while first < pairs {
            let rows = min(Self.block, pairs - first)
            // hidden = relu(decoder[s] + encoder[t]) for the pairs of this block
            hidden.withUnsafeMutableBufferPointer { hp in
                encoder.withUnsafeBufferPointer { ep in
                    decoder.withUnsafeBufferPointer { dp in
                        for r in 0..<rows {
                            let pair = first + r
                            let s = pair / frames, t = pair % frames
                            let row = hp.baseAddress! + r * h
                            vDSP_vadd(dp.baseAddress! + s * h, 1, ep.baseAddress! + t * h, 1, row, 1, vDSP_Length(h))
                        }
                        var zero: Float = 0
                        vDSP_vthres(hp.baseAddress!, 1, &zero, hp.baseAddress!, 1, vDSP_Length(rows * h))
                    }
                }
            }
            // logits = hidden · outputWeight + bias
            logits.withUnsafeMutableBufferPointer { lp in
                affine(hidden, rows: rows, inputs: h, outputWeight, outputs: v, bias: outputBias, into: lp.baseAddress!)
            }
            logits.withUnsafeBufferPointer { lp in
                for r in 0..<rows {
                    let row = lp.baseAddress! + r * v
                    // log-sum-exp over the vocabulary
                    var top: Float = 0
                    vDSP_maxv(row, 1, &top, vDSP_Length(v))
                    var negTop = -top
                    scratch.withUnsafeMutableBufferPointer { sp in
                        vDSP_vsadd(row, 1, &negTop, sp.baseAddress!, 1, vDSP_Length(v))
                        var n = Int32(v)
                        vvexpf(sp.baseAddress!, sp.baseAddress!, &n)
                    }
                    var sum: Float = 0
                    vDSP_sve(scratch, 1, &sum, vDSP_Length(v))
                    let norm = top + log(sum)
                    let pair = first + r
                    visit(
                        pair / frames, pair % frames,
                        { token in row[token] - norm },
                        { token in
                            let value = row[token]
                            var higher = 0
                            for i in 0..<v where row[i] > value { higher += 1 }
                            return higher
                        })
                }
            }
            first += rows
        }
    }
}
