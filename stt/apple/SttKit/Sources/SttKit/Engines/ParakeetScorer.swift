import CoreML
import FluidAudio
import Foundation

/// Scores word-list candidates with Parakeet v3 (ADR 0003): runs preprocessor → encoder →
/// decoder → joint itself, from `AsrModels`' public models, because `AsrManager` keeps them to
/// itself. Only used inside `ParakeetAsrEngine`, which serializes the calls.
/// The models take fixed 15 s windows; longer audio is cut into windows that overlap by 2 s,
/// and each frame is taken from the window where it is furthest from an edge.
struct ParakeetScorer {
    private let preprocessor: MLModel
    private let encoder: MLModel
    private let decoder: MLModel
    private let joint: MLModel
    private let blankId: Int
    private let decoderLayers: Int
    /// The joint as matrix products, read from the compiled model; `nil` falls back to one Core ML
    /// joint call per frame and decoder state (about 50× slower).
    private let fastJoint: ParakeetJoint?
    private let fastDecoder: ParakeetDecoder?

    static let windowSamples = 240_000
    static let samplesPerFrame = 1_280
    static let overlapSamples = 32_000

    /// A term whose first token is not among the joint's best this many at any frame is not scored.
    static let plausibleRank = 64

    /// - Parameter modelDirectory: the folder with the compiled models, for the joint's weights.
    init?(models: AsrModels, modelDirectory: URL?) {
        guard let encoder = models.encoder else { return nil }
        preprocessor = models.preprocessor
        self.encoder = encoder
        decoder = models.decoder
        joint = models.joint
        blankId = models.version.blankId
        decoderLayers = models.version.decoderLayers
        // Both or neither: the matrix path needs the decoder's state as floats.
        let joint = modelDirectory.flatMap {
            try? ParakeetJoint(
                compiledModel: $0.appendingPathComponent("JointDecisionv3.mlmodelc"),
                vocabularySize: models.version.blankId + 1)
        }
        let decoder = modelDirectory.flatMap {
            try? ParakeetDecoder(compiledModel: $0.appendingPathComponent("Decoder.mlmodelc"))
        }
        fastJoint = decoder == nil ? nil : joint
        fastDecoder = joint == nil ? nil : decoder
    }

    /// Encoder frames of a job's audio, with the encoder half of the joint when it runs as matrix
    /// products.
    struct Encoded {
        var frames: [[Float]]
        var projected: [Float]?
    }

    func encodeForScoring(_ samples: [Float]) throws -> Encoded {
        let frames = try encodeAll(samples)
        let projected = fastJoint.map { joint in
            joint.projectEncoder(frames.flatMap { $0 }, count: frames.count)
        }
        return Encoded(frames: frames, projected: projected)
    }

    /// One candidate of a scoring job: its frames, the tokens before it, and its token sequences.
    struct Candidate {
        var frames: Range<Int>
        var context: [Int]
        var sequences: [[Int]]
    }

    /// ``lattice(_:frames:context:sequences:)`` for every candidate of a job; with the matrix joint
    /// and decoder when there are, all decoder steps of the job in one batch.
    func lattices(_ encoded: Encoded, _ candidates: [Candidate]) throws -> [[[[(emit: Float, blank: Float)]]]] {
        guard let fastJoint, let fastDecoder, let projected = encoded.projected else {
            return try candidates.map {
                try lattice(encoded.frames, frames: $0.frames, context: $0.context, sequences: $0.sequences)
            }
        }
        // Each sequence after its candidate's context. outputs[item][k]: after blank and k tokens.
        var items: [[Int]] = []
        var firstItem: [Int] = []
        for candidate in candidates {
            firstItem.append(items.count)
            for sequence in candidate.sequences { items.append(candidate.context + sequence) }
        }
        let outputs = fastDecoder.outputs(after: items, start: blankId)
        return candidates.enumerated().map { c, candidate in
            let n = candidate.context.count
            let mine = outputs[firstItem[c]..<(firstItem[c] + candidate.sequences.count)]
            return fastLattice(
                fastJoint, projected: projected, frameCount: encoded.frames.count, frames: candidate.frames,
                start: mine.first.map { $0[n] } ?? [],
                prefixes: mine.map { Array($0[(n + 1)...]) }, sequences: candidate.sequences)
        }
    }

    /// The lattice of one candidate from decoder outputs: `start` after its context, and per
    /// sequence the outputs after each of its tokens.
    private func fastLattice(
        _ joint: ParakeetJoint, projected: [Float], frameCount count: Int, frames range: Range<Int>,
        start: [Float], prefixes: [[[Float]]], sequences: [[Int]]
    ) -> [[[(emit: Float, blank: Float)]]] {
        let lo = min(range.lowerBound, count), hi = max(lo, min(range.upperBound, count))
        let frames = hi - lo, h = joint.hiddenWidth
        guard frames > 0, !start.isEmpty else { return [] }
        let enc = Array(projected[(lo * h)..<(hi * h)])
        var out = sequences.map { seq in
            [[(emit: Float, blank: Float)]](
                repeating: [(emit: Float, blank: Float)](repeating: (-30, -30), count: seq.count + 1),
                count: frames)
        }
        // Every sequence starts from the context state; that pass also says which terms can win.
        var plausible = sequences.indices.map { $0 == 0 }
        joint.logProbs(encoder: enc, frames: frames, decoder: joint.projectDecoder(start, count: 1), states: 1) {
            _, t, lp, rank in
            let blank = lp(blankId)
            for (i, sequence) in sequences.enumerated() {
                out[i][t][0].blank = blank
                guard let token = sequence.first else { continue }
                out[i][t][0].emit = lp(token)
                if !plausible[i], rank(token) < Self.plausibleRank { plausible[i] = true }
            }
        }
        guard plausible.dropFirst().contains(true) else { return [] }
        for i in sequences.indices where !plausible[i] {
            for t in 0..<frames { out[i][t][0].emit = -30 }
        }
        // Then the state after each prefix of each term that can win.
        var states: [Float] = []
        var owners: [(sequence: Int, k: Int)] = []
        for (i, sequence) in sequences.enumerated() where plausible[i] {
            for k in sequence.indices {
                states += prefixes[i][k]
                owners.append((i, k + 1))
            }
        }
        joint.logProbs(
            encoder: enc, frames: frames, decoder: joint.projectDecoder(states, count: owners.count),
            states: owners.count
        ) { s, t, lp, _ in
            let (i, k) = owners[s]
            out[i][t][k] = (emit: k < sequences[i].count ? lp(sequences[i][k]) : -30, blank: lp(blankId))
        }
        return out
    }

    /// The values of a decoder output (`[1, 640, 1]`), as floats.
    private static func floats(_ array: MLMultiArray) throws -> [Float] {
        try read(array) { p in Array(UnsafeBufferPointer(start: p, count: array.count)) }
    }

    /// For each token sequence and each encoder frame of `encoded` in `frames`: per prefix length
    /// k = 0…n, the log-probability of the sequence's next token (k < n) and of blank, with the
    /// decoder fed the start token, `context`, then the sequence's first k tokens. A token outside
    /// the joint's top-k gets the lowest top-k log-probability minus 1. One batch of joint calls.
    func lattice(
        _ encoded: [[Float]], frames range: Range<Int>, context: [Int], sequences: [[Int]]
    ) throws -> [[[(emit: Float, blank: Float)]]] {
        let lo = min(range.lowerBound, encoded.count), hi = min(range.upperBound, encoded.count)
        let frames = Array(encoded[lo..<max(lo, hi)])
        let start = try decoderState(after: context)
        // Every sequence starts from the context: one joint pass for that first.
        let first = try joint(frames, decoderSteps: [start.step])
        /// The log-probability of `token` (-1: none, the lowest there is).
        func lp(_ scored: ([UInt32], [Float]), _ token: Int) -> Float {
            let (ids, lps) = scored
            let floor = (lps.min() ?? -20) - 1
            guard token >= 0 else { return floor }
            return ids.firstIndex(of: UInt32(token)).map { lps[$0] } ?? floor
        }
        // A term whose first token is nowhere among the joint's best cannot win: not scored.
        let plausible = sequences.enumerated().map { i, sequence in
            i == 0 || sequence.first.map { token in
                first.contains { ids, _ in ids.contains(UInt32(token)) }
            } ?? false
        }
        guard plausible.dropFirst().contains(true) else { return [] }
        var steps: [MLMultiArray] = []
        var owners: [(sequence: Int, k: Int)] = []
        for (i, sequence) in sequences.enumerated() where plausible[i] {
            var state = start
            for (k, token) in sequence.enumerated() {
                state = try advance(state, with: token)
                steps.append(state.step)
                owners.append((i, k + 1))
            }
        }
        let rest = try joint(frames, decoderSteps: steps)
        var out = sequences.map { seq in
            [[(emit: Float, blank: Float)]](
                repeating: [(emit: Float, blank: Float)](repeating: (-30, -30), count: seq.count + 1),
                count: frames.count)
        }
        for (i, sequence) in sequences.enumerated() {
            for t in frames.indices {
                let emit = sequence.isEmpty || !plausible[i] ? lp(first[t], -1) : lp(first[t], sequence[0])
                out[i][t][0] = (emit: plausible[i] ? emit : -30, blank: lp(first[t], blankId))
            }
        }
        for (s, owner) in owners.enumerated() {
            let sequence = sequences[owner.sequence]
            for t in frames.indices {
                let scored = rest[s * frames.count + t]
                out[owner.sequence][t][owner.k] = (
                    emit: owner.k < sequence.count ? lp(scored, sequence[owner.k]) : lp(scored, -1),
                    blank: lp(scored, blankId)
                )
            }
        }
        return out
    }

    /// Encoder frames for the whole audio: 15 s windows overlapping by 2 s, each frame taken from
    /// the window where it is furthest from an edge.
    func encodeAll(_ samples: [Float]) throws -> [[Float]] {
        let totalFrames = (samples.count + Self.samplesPerFrame - 1) / Self.samplesPerFrame
        var out = [[Float]](repeating: [], count: totalFrames)
        let stride = Self.windowSamples - Self.overlapSamples
        var start = 0
        repeat {
            let end = min(start + Self.windowSamples, samples.count)
            let window = try encode(Array(samples[start..<end]))
            let firstFrame = start / Self.samplesPerFrame
            let ownFrom = start == 0 ? 0 : firstFrame + Self.overlapSamples / 2 / Self.samplesPerFrame
            let ownTo =
                end == samples.count
                ? totalFrames : firstFrame + (Self.windowSamples - Self.overlapSamples / 2) / Self.samplesPerFrame
            for frame in max(ownFrom, firstFrame)..<max(max(ownFrom, firstFrame), min(ownTo, firstFrame + window.count, totalFrames)) {
                out[frame] = window[frame - firstFrame]
            }
            if end == samples.count { break }
            start += stride
        } while true
        let width = out.first(where: { !$0.isEmpty })?.count ?? 1024
        return out.map { $0.isEmpty ? [Float](repeating: 0, count: width) : $0 }
    }

    /// Encoder frames (1024 values each) for at most 15 s of audio.
    private func encode(_ samples: [Float]) throws -> [[Float]] {
        let audio = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        let pointer = audio.dataPointer.bindMemory(to: Float.self, capacity: Self.windowSamples)
        pointer.initialize(repeating: 0, count: Self.windowSamples)
        samples.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: samples.count) }
        let length = try MLMultiArray(shape: [1], dataType: .int32)
        length[0] = NSNumber(value: samples.count)
        let mel = try preprocessor.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["audio_signal": audio, "audio_length": length]))
        let encoded = try encoder.prediction(from: mel)
        guard let output = encoded.featureValue(for: "encoder")?.multiArrayValue,
            let frames = encoded.featureValue(for: "encoder_length")?.multiArrayValue?[0].intValue
        else { throw ScorerError.badOutput }
        let usable = min(frames, (samples.count + Self.samplesPerFrame - 1) / Self.samplesPerFrame)
        let hidden = output.shape[1].intValue
        let s1 = output.strides[1].intValue, s2 = output.strides[2].intValue
        return try (0..<usable).map { t in
            try Self.read(output) { p in (0..<hidden).map { p[$0 * s1 + t * s2] } }
        }
    }

    /// The prediction network after some tokens: its output for the joint and its LSTM state.
    struct DecoderState {
        var step: MLMultiArray
        var h: MLMultiArray
        var c: MLMultiArray
    }

    /// The decoder after the start token (blank) and then `tokens`, from a zero state.
    private func decoderState(after tokens: [Int]) throws -> DecoderState {
        let zeros = { () throws -> MLMultiArray in
            let a = try MLMultiArray(shape: [NSNumber(value: self.decoderLayers), 1, 640], dataType: .float32)
            for i in 0..<a.count { a[i] = 0 }
            return a
        }
        var state = try advance(DecoderState(step: try zeros(), h: try zeros(), c: try zeros()), with: blankId)
        for token in tokens { state = try advance(state, with: token) }
        return state
    }

    private func advance(_ state: DecoderState, with token: Int) throws -> DecoderState {
        let targets = try MLMultiArray(shape: [1, 1], dataType: .int32)
        targets[0] = NSNumber(value: token)
        let targetLength = try MLMultiArray(shape: [1], dataType: .int32)
        targetLength[0] = 1
        let out = try decoder.prediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "targets": targets, "target_length": targetLength, "h_in": state.h, "c_in": state.c,
            ]))
        guard let step = out.featureValue(for: "decoder")?.multiArrayValue,
            let h = out.featureValue(for: "h_out")?.multiArrayValue,
            let c = out.featureValue(for: "c_out")?.multiArrayValue
        else { throw ScorerError.badOutput }
        return DecoderState(step: step, h: h, c: c)
    }

    /// The joint for every decoder step and encoder frame (step-major), in one batch: top-k ids
    /// and their log-probabilities (log-softmax over the top k).
    private func joint(_ frames: [[Float]], decoderSteps: [MLMultiArray]) throws -> [([UInt32], [Float])] {
        guard !frames.isEmpty, !decoderSteps.isEmpty else { return [] }
        let encoderSteps: [MLMultiArray] = try frames.map { frame in
            let step = try MLMultiArray(shape: [1, NSNumber(value: frame.count), 1], dataType: .float32)
            let p = step.dataPointer.bindMemory(to: Float.self, capacity: frame.count)
            frame.withUnsafeBufferPointer { p.update(from: $0.baseAddress!, count: frame.count) }
            return step
        }
        var inputs: [MLFeatureProvider] = []
        inputs.reserveCapacity(frames.count * decoderSteps.count)
        for decoderStep in decoderSteps {
            for encoderStep in encoderSteps {
                inputs.append(try MLDictionaryFeatureProvider(dictionary: [
                    "encoder_step": encoderStep, "decoder_step": decoderStep,
                ]))
            }
        }
        let outputs = try joint.predictions(from: MLArrayBatchProvider(array: inputs), options: MLPredictionOptions())
        return try (0..<outputs.count).map { i in
            let out = outputs.features(at: i)
            guard let ids = out.featureValue(for: "top_k_ids")?.multiArrayValue,
                let logits = out.featureValue(for: "top_k_logits")?.multiArrayValue
            else { throw ScorerError.badOutput }
            let k = ids.count
            let idList = (0..<k).map { UInt32(truncatingIfNeeded: ids[$0].int32Value) }
            let values = (0..<k).map { logits[$0].floatValue }
            let top = values.max() ?? 0
            let norm = top + log(values.reduce(0) { $0 + exp($1 - top) })
            return (idList, values.map { $0 - norm })
        }
    }

    /// For tests: how far the matrix decoder and joint are from Core ML's, on the encoder frames
    /// of `samples` after `context`. `nil` without the matrix path.
    func matrixDifferences(samples: [Float], context: [Int]) throws
        -> (decoder: Float, joint: Float, sameBest: Int, frames: Int)?
    {
        guard let fastJoint, let fastDecoder else { return nil }
        let encoded = try encodeForScoring(samples)
        guard let projected = encoded.projected, let mine = fastDecoder.outputs(after: [context], start: blankId)[0].last
        else { return nil }
        let step = try decoderState(after: context).step
        let decoder = zip(mine, try Self.floats(step)).map { abs($0 - $1) }.max() ?? .infinity
        let coreml = try joint(encoded.frames, decoderSteps: [step])
        var worst: Float = 0, same = 0
        fastJoint.logProbs(
            encoder: projected, frames: encoded.frames.count, decoder: fastJoint.projectDecoder(mine, count: 1),
            states: 1
        ) { _, t, lp, rank in
            // Core ML normalizes over its top 64 only: compare differences to the best token.
            let (ids, lps) = coreml[t]
            if rank(Int(ids[0])) == 0 { same += 1 }
            for (id, value) in zip(ids, lps) {
                worst = max(worst, abs((lp(Int(id)) - lp(Int(ids[0]))) - (value - lps[0])))
            }
        }
        return (decoder, worst, same, encoded.frames.count)
    }

    /// For tests: the scorer for the Parakeet models in `directory`, if they are there.
    static func load(from directory: URL) async throws -> ParakeetScorer? {
        guard AsrModels.modelsExist(at: directory, version: .v3) else { return nil }
        // On the CPU: preparing the models for the Neural Engine takes longer than the test.
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        let models = try await AsrModels.load(
            from: directory, configuration: configuration, version: .v3, encoderComputeUnits: .cpuOnly)
        return ParakeetScorer(models: models, modelDirectory: directory)
    }

    private static func read<T>(_ array: MLMultiArray, _ body: (UnsafePointer<Float>) throws -> T) throws -> T {
        switch array.dataType {
        case .float32:
            return try body(array.dataPointer.bindMemory(to: Float.self, capacity: array.count))
        case .float16:
            let p = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
            let converted = (0..<array.count).map { Float(p[$0]) }
            return try converted.withUnsafeBufferPointer { try body($0.baseAddress!) }
        default:
            throw ScorerError.badOutput
        }
    }

    enum ScorerError: Error { case badOutput }
}
