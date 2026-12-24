import Foundation
import os

/// What the transcript UI reacts to.
public enum TranscriptEvent: Sendable, Equatable {
    /// A segment's text changed; `status` says whether it can still change.
    case updated(Segment)
    /// A segment is final (until a correction revises it).
    case finalized(Segment)
    /// A segment shown earlier turned out to be noise.
    case removed(segmentId: UInt64)
    /// The final speakers are known: read the whole transcript again.
    case speakersUpdated
}

public enum SessionHostError: Error, Equatable {
    /// The configuration asks for voice activity detection but no detector was given.
    case noVoiceActivityDetector
}

/// Owns one `SttCore` and runs the work items it asks for on the engines.
///
/// The core is sans-IO: it never touches audio devices, files, models or threads. The host feeds it
/// 16 kHz audio, runs each `RunVad` job on the voice activity detector and each `RunAsr` job on the
/// speech recognizer, and hands the results back.
public actor SessionHost {
    public struct Stats: Sendable, Equatable {
        public var jobs = 0
        public var liveJobs = 0
        public var vadJobs = 0
        public var engineSeconds = 0.0
        public var vadSeconds = 0.0
        /// Live passes not run because transcription was behind the recording.
        public var skippedLiveJobs = 0
        /// Voice embeddings for live speaker labels.
        public var embedJobs = 0
        public var embedSeconds = 0.0
        /// Telling speakers apart in the whole recording, at the end: for a file whose speakers
        /// were told apart alongside transcription (``SessionHost/startDiarization()``), only the
        /// wait for them after the transcription was done.
        public var diarizationSeconds = 0.0
        /// The speaker pass's own time, from its start to its end (alongside transcription, or
        /// at the end).
        public var speakerPassSeconds = 0.0
        /// Scoring word-list candidates against the audio.
        public var scoringJobs = 0
        public var scoringSeconds = 0.0
        /// Scoring jobs that reached the most candidates an utterance gets
        /// (`wordListMaxCandidates()`): a long word list may have lost candidates there.
        public var scoringCapped = 0
    }

    public private(set) var stats = Stats()
    /// The settings the host was made with (for tests).
    let config: CoreConfig
    private let core: SttCore
    private let asr: any AsrEngine
    /// The core has the recognizer's token pieces (needed once a word list has a term).
    private var piecesSet = false
    private let vad: (any VoiceActivityDetector)?
    private let speakers: (any SpeakerEngine)?
    private var speakerProgress: (@Sendable (Double) -> Void)?
    /// A diarization of the whole source started early (see ``startDiarization()``).
    private var earlyDiarization: Task<(turns: [SpeakerTurn], seconds: Double), Error>?
    private var vadStream: (any VadStream)?
    /// The detector's state to go on from (a resumed recording).
    private let restoredDetector: [Float]?
    /// With `keepsDetectorStates`: the detector's state after each frame, by the sample it ends at,
    /// until a checkpoint past it.
    private var detectorStates: [Int: [Float]] = [:]
    private let keepsDetectorStates: Bool
    /// Where work items read their audio: a file, or what was pushed so far.
    private let source: (any AudioSource)?
    private var memory: [Float] = []
    /// Samples of `source` handed to the core so far.
    public private(set) var fed = 0
    private let liveBacklogLimit: Int?

    /// - Parameter source: audio to transcribe with ``feed(upTo:)``. Without one, the host keeps what
    ///   ``push(_:)`` gives it in memory (M2 replaces that with the recording store).
    /// - Parameters:
    ///   - resume: a recording's journal (see `readJournal`). With a checkpoint, the host continues
    ///     from there: its segments are kept and ``feed(upTo:)`` starts at the checkpoint.
    ///   - liveBacklogLimit: skip live passes whose audio ends more than this many samples before
    ///     the end of `source` (transcription is behind): the text would be out of date.
    ///   - speakers: tells speakers apart when the configuration asks for it. Without one, the
    ///     transcript has no speakers.
    ///   - detectorState: the voice activity detector's state at the checkpoint of `resume`
    ///     (``detectorState(at:)``), so speech is heard as it would have been without the crash.
    ///   - keepsDetectorStates: remember the detector's state for ``detectorState(at:)``.
    public init(
        asr: any AsrEngine, vad: (any VoiceActivityDetector)? = nil,
        speakers: (any SpeakerEngine)? = nil,
        config: CoreConfig = defaultConfig(), source: (any AudioSource)? = nil,
        resume: JournalState? = nil, liveBacklogLimit: Int? = nil,
        detectorState: [Float]? = nil, keepsDetectorStates: Bool = false
    ) throws {
        if config.segmenter == .vad && vad == nil { throw SessionHostError.noVoiceActivityDetector }
        self.config = config
        self.liveBacklogLimit = liveBacklogLimit
        restoredDetector = resume?.checkpoint == nil ? nil : detectorState
        self.keepsDetectorStates = keepsDetectorStates
        self.asr = asr
        self.vad = vad
        self.speakers = speakers
        self.source = source
        if let resume, let checkpoint = resume.checkpoint {
            precondition(source != nil, "resuming needs the recording's audio")
            core = SttCore.resume(config: config, checkpoint: checkpoint, segments: resume.segments)
            fed = Int(checkpoint.resumeSample)
        } else {
            core = SttCore(config: config)
        }
        if !config.vocabulary.isEmpty || resume?.checkpoint?.vocabulary?.isEmpty == false {
            core.setTokenPieces(pieces: asr.tokenPieces)
            piecesSet = true
        }
    }

    /// Replaces the word list for the utterances not transcribed yet (ADR 0010): which list an
    /// utterance gets depends only on where it is, not on how fast the engines answer, so this can
    /// be called while transcription runs. The same words again change nothing.
    public func setVocabulary(_ terms: [Term]) {
        if !terms.isEmpty && !piecesSet {
            core.setTokenPieces(pieces: asr.tokenPieces)
            piecesSet = true
        }
        core.setVocabulary(terms: terms)
    }

    /// The word list in use now, with the first segment each word was used for.
    public func vocabulary() -> [VocabularyTerm] { core.vocabulary() }

    /// Where a new host could pick up after a crash; store it with the final segments.
    public func checkpoint() -> Checkpoint { core.checkpoint() }

    /// The voice activity detector's state at `checkpoint`'s resume point, to store with it (nil
    /// when there is none to keep: no detector with memory, or nothing heard yet). Forgets the
    /// states before it, as later checkpoints never go back.
    public func detectorState(at checkpoint: Checkpoint) -> [Float]? {
        let at = Int(checkpoint.resumeSample)
        detectorStates = detectorStates.filter { $0.key >= at }
        return detectorStates[at]
    }

    /// Reports how far telling speakers apart is, 0...1, while ``finish()`` waits for it: once
    /// for each percent. The engine reports every two seconds of audio, and whoever shows it
    /// would fall behind the work itself.
    public func onSpeakerProgress(_ progress: @escaping @Sendable (Double) -> Void) {
        let steps = PercentSteps()
        speakerProgress = { if steps.advance(to: $0) { progress($0) } }
    }

    /// Starts telling speakers apart in the whole source now, alongside transcription, for a
    /// finished file whose audio is all there. ``finish()`` uses the result.
    public func startDiarization() {
        guard let speakers, let source, earlyDiarization == nil else { return }
        let progress = speakerProgress ?? { _ in }
        earlyDiarization = Task {
            let clock = ContinuousClock.now
            let turns = try await speakers.diarize(source, upTo: source.sampleCount, progress: progress)
            return (turns, (ContinuousClock.now - clock).seconds)
        }
    }

    /// Feeds 16 kHz mono samples (any chunk size) and returns the events they caused.
    public func push(_ samples: [Float]) async throws -> [TranscriptEvent] {
        precondition(source == nil, "push(_:) is for hosts without an audio source")
        memory.append(contentsOf: samples)
        return try await run(core.pushAudio(samples: samples))
    }

    /// Hands the core the source's audio up to `end` (a sample index).
    public func feed(upTo end: Int) async throws -> [TranscriptEvent] {
        guard let source else { preconditionFailure("feed(upTo:) needs an audio source") }
        let end = min(end, source.sampleCount)
        guard end > fed else { return [] }
        let samples = try source.read(fed..<end)
        fed = end
        return try await run(core.pushAudio(samples: samples))
    }

    /// Ends the stream: closes the open utterance and waits for its final pass.
    public func finish() async throws -> [TranscriptEvent] {
        try await run(core.finish())
    }

    /// Everything transcribed so far, in time order.
    public func transcript() -> Transcript { core.transcript() }

    private func read(_ range: Range<Int>) throws -> [Float] {
        if let source { return try source.read(range) }
        return Array(memory[range.clamped(to: 0..<memory.count)])
    }

    private var audio: any AudioSource { source ?? InMemoryAudio(memory) }

    private func run(_ outputs: [Output]) async throws -> [TranscriptEvent] {
        var queue = outputs[...]
        var events: [TranscriptEvent] = []
        while let output = queue.popFirst() {
            try Task.checkCancellation()
            switch output {
            case .runVad(let job):
                stats.vadJobs += 1
                let samples = try read(Int(job.startSample)..<Int(job.endSample))
                let size = Int(job.frameSamples)
                let frames = stride(from: 0, to: samples.count, by: size).map {
                    Array(samples[$0..<min($0 + size, samples.count)])
                }
                let clock = ContinuousClock.now
                let probabilities = try await vadStream(frames, from: Int(job.startSample))
                stats.vadSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitVad(jobId: job.jobId, probabilities: probabilities))
            case .runAsr(let job)
                where job.pass == .live && liveBacklogLimit.map({ (source?.sampleCount ?? fed) - Int(job.endSample) > $0 }) == true:
                _ = core.cancelLive(jobId: job.jobId)
                stats.skippedLiveJobs += 1
            case .runAsr(let job):
                stats.jobs += 1
                if job.pass == .live { stats.liveJobs += 1 }
                let samples = try read(Int(job.contextStartSample)..<Int(job.endSample))
                let clock = ContinuousClock.now
                let result = try await asr.transcribe(samples)
                stats.engineSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitAsr(jobId: job.jobId, result: result))
            case .runEmbedding(let job):
                stats.embedJobs += 1
                let clock = ContinuousClock.now
                let ranges = job.windows.map { Int($0.startSample)..<Int($0.endSample) }
                let embeddings = try await speakers?.embed(audio, ranges: ranges) ?? []
                stats.embedSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitEmbedding(jobId: job.jobId, embeddings: embeddings))
            case .runDiarization(let job):
                let clock = ContinuousClock.now
                let turns: [SpeakerTurn]
                if let earlyDiarization, Int(job.endSample) == source?.sampleCount {
                    let early = try await earlyDiarization.value
                    turns = early.turns
                    stats.speakerPassSeconds += early.seconds
                } else if let speakers {
                    // Say at once that speakers are being recognized: the engine's first report
                    // can take a while.
                    speakerProgress?(0)
                    turns = try await speakers.diarize(
                        audio, upTo: Int(job.endSample), progress: speakerProgress ?? { _ in })
                    stats.speakerPassSeconds += (ContinuousClock.now - clock).seconds
                } else {
                    turns = []
                }
                stats.diarizationSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitDiarization(jobId: job.jobId, turns: turns))
            case .runScoring(let job):
                stats.scoringJobs += 1
                if job.candidates.count >= Int(wordListMaxCandidates()) { stats.scoringCapped += 1 }
                let clock = ContinuousClock.now
                let audio = try read(Int(job.audio.startSample)..<Int(job.audio.endSample))
                let scores = try await asr.score(job, audio: audio)
                stats.scoringSeconds += (ContinuousClock.now - clock).seconds
                queue.append(contentsOf: core.submitScores(jobId: job.jobId, scores: scores))
            case .speakersUpdated:
                events.append(.speakersUpdated)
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

    private func vadStream(_ frames: [[Float]], from start: Int) async throws -> [Float] {
        if vadStream == nil, let vad {
            if let restoredDetector {
                vadStream = await vad.makeStream(restoring: restoredDetector)
            } else {
                vadStream = await vad.makeStream()
            }
        }
        guard let vadStream else { throw SessionHostError.noVoiceActivityDetector }
        guard keepsDetectorStates, await vadStream.state() != nil else {
            return try await vadStream.probabilities(frames)
        }
        var probabilities: [Float] = []
        probabilities.reserveCapacity(frames.count)
        var at = start
        for frame in frames {
            probabilities += try await vadStream.probabilities([frame])
            at += frame.count
            detectorStates[at] = await vadStream.state()
        }
        return probabilities
    }
}

extension SessionHost {
    /// Streams a whole buffer through a new session in 20 ms chunks, as a live source would.
    public static func transcribe(
        _ samples: [Float], asr: any AsrEngine, vad: (any VoiceActivityDetector)? = nil,
        config: CoreConfig = defaultConfig()
    ) -> AsyncThrowingStream<TranscriptEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let host = try SessionHost(asr: asr, vad: vad, config: config)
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

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// Lets a progress through only when it is a whole percent further.
final class PercentSteps: Sendable {
    private let last = OSAllocatedUnfairLock(initialState: -1)

    func advance(to progress: Double) -> Bool {
        guard progress.isFinite else { return false }
        let percent = Int(min(max(progress, 0), 1) * 100)
        return last.withLock { last in
            guard percent > last else { return false }
            last = percent
            return true
        }
    }
}
