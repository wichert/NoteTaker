// Swift host for the stt-core round-trip benchmark (via UniFFI).
// The fake engine lives in Swift, as a real engine adapter would.
import Foundation

func fakeAsr(_ numSamples: UInt64) -> AsrResult {
    let secs = Double(numSamples) / 16000
    let n = Int((secs * 3).rounded(.up))
    let step = secs / Double(max(n, 1))
    var tokens: [Token] = []
    tokens.reserveCapacity(n)
    for i in 0..<n {
        tokens.append(Token(text: i % 2 == 0 ? "▁woord" : "en.", start: Double(i) * step,
                            end: Double(i + 1) * step, confidence: 0.9))
    }
    return AsrResult(kind: .sentencePiece, tokens: tokens)
}

let minutes = Int(CommandLine.arguments.dropFirst().first ?? "60") ?? 60
let audio = syntheticAudio(seconds: UInt32(minutes * 60), seed: 42)
let core = SttCore(config: defaultConfig())
var jobs = 0, finals = 0, words = 0, pushes = 0

func handle(_ outs: [Output]) {
    var queue = outs
    while let o = queue.popLast() {
        switch o {
        case .runAsr(let job):
            jobs += 1
            queue.append(contentsOf: core.submitAsr(jobId: job.jobId, result: fakeAsr(job.endSample - job.startSample)))
        case .segmentFinalized(let segment):
            finals += 1
            words += segment.sentences.reduce(0) { $0 + $1.words.count }
        default:
            break
        }
    }
}

let t0 = DispatchTime.now().uptimeNanoseconds
var i = 0
while i < audio.count {
    let end = min(i + 320, audio.count)
    handle(core.pushAudio(samples: Array(audio[i..<end])))
    pushes += 1
    i = end
}
handle(core.finish())
let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
print("{\"host\":\"swift-uniffi\",\"audio_minutes\":\(minutes),\"pushes\":\(pushes),\"jobs\":\(jobs),\"final_segments\":\(finals),\"words\":\(words),\"total_ms\":\(ms),\"us_per_push\":\(ms * 1000 / Double(pushes))}")
