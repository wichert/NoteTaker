import Foundation

/// What the transcript UI reacts to.
public enum TranscriptEvent: Sendable, Equatable {
    /// A segment's text changed; `status` says whether it can still change.
    case updated(Segment)
    /// A segment is final (until a correction revises it).
    case finalized(Segment)
    /// A segment shown earlier turned out to be noise.
    case removed(segmentId: UInt64)
}

/// Owns one `SttCore` and runs the work items it asks for on the engines.
///
/// The core is sans-IO: it never touches audio devices, files, models or threads. The host feeds it
/// 16 kHz audio, runs each `RunAsr` job on the ASR engine and hands the result back.
public actor SessionHost {
    public struct Stats: Sendable, Equatable {
        public var jobs = 0
        public var liveJobs = 0
        public var engineSeconds = 0.0
    }

    public private(set) var stats = Stats()
    private let core: SttCore
    private let asr: any AsrEngine
    // M0: the 16 kHz audio is kept in memory. The recording store replaces this in M1/M2.
    private var audio: [Float] = []

    public init(asr: any AsrEngine, config: CoreConfig = defaultConfig()) {
        self.asr = asr
        core = SttCore(config: config)
    }

    /// Feeds 16 kHz mono samples (any chunk size) and returns the events they caused.
    public func push(_ samples: [Float]) async throws -> [TranscriptEvent] {
        audio.append(contentsOf: samples)
        return try await run(core.pushAudio(samples: samples))
    }

    /// Ends the stream: closes the open utterance and waits for its final pass.
    public func finish() async throws -> [TranscriptEvent] {
        try await run(core.finish())
    }

    private func run(_ outputs: [Output]) async throws -> [TranscriptEvent] {
        var queue = outputs[...]
        var events: [TranscriptEvent] = []
        while let output = queue.popFirst() {
            switch output {
            case .runAsr(let job):
                stats.jobs += 1
                if job.pass == .live { stats.liveJobs += 1 }
                let end = min(Int(job.endSample), audio.count)
                let start = min(Int(job.contextStartSample), end)
                let clock = ContinuousClock.now
                let result = try await asr.transcribe(Array(audio[start..<end]))
                stats.engineSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitAsr(jobId: job.jobId, result: result))
            case .segmentUpdated(let segment):
                events.append(.updated(segment))
            case .segmentFinalized(let segment):
                events.append(.finalized(segment))
            case .segmentRemoved(let id):
                events.append(.removed(segmentId: id))
            }
        }
        return events
    }
}

extension SessionHost {
    /// Streams a whole buffer through a new session in 20 ms chunks, as a live source would.
    public static func transcribe(
        _ samples: [Float], asr: any AsrEngine, config: CoreConfig = defaultConfig()
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let host = SessionHost(asr: asr, config: config)
                    var i = 0
                    while i < samples.count {
                        let end = min(i + 320, samples.count)
                        for event in try await host.push(Array(samples[i..<end])) { continuation.yield(event) }
                        i = end
                    }
                    for event in try await host.finish() { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
