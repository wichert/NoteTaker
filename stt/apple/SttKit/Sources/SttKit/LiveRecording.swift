import Foundation

/// A recording being made in the app.
///
/// Audio goes to disk as it comes in (`audio-16k.f32`), transcription follows it, and every final
/// segment is written to the recording's journal with a checkpoint. If the app quits or crashes, a
/// new `LiveRecording` for the same recording picks up from the last checkpoint: to keep
/// recording, or only to finish what was captured.
public actor LiveRecording {
    public enum Mode: Sendable {
        /// Recording: live text while someone speaks, then the final pass per utterance.
        case record
        /// Finishing an interrupted recording: the final pass over what was captured, nothing new.
        case finish
    }

    public struct Status: Sendable, Equatable {
        /// Seconds recorded.
        public var duration: Double = 0
        /// Seconds recorded but not transcribed yet.
        public var backlog: Double = 0
        /// Loudness of the latest audio, 0...1, for a level meter.
        public var level: Float = 0

        public init(duration: Double = 0, backlog: Double = 0, level: Float = 0) {
            self.duration = duration
            self.backlog = backlog
            self.level = level
        }
    }

    public enum Event: Sendable {
        case transcript(TranscriptEvent)
        case status(Status)
        /// After Stop: how far telling the speakers apart is, 0...1.
        case speakers(Double)
        /// Transcription stopped (the recording itself is safe on disk).
        case failed(any Error)
    }

    /// Live passes are skipped once transcription is this far behind the recording.
    static let liveBacklogLimit = 2 * 16_000
    /// Most audio handed to the core at once while catching up.
    static let step = 30 * 16_000

    public private(set) var recording: Recording
    public private(set) var status = Status()
    /// The largest backlog so far, in seconds.
    public private(set) var maxBacklog = 0.0
    public nonisolated let events: AsyncStream<Event>
    private let output: AsyncStream<Event>.Continuation
    private let store: RecordingStore
    private let audio: AppendableAudioFile
    private let host: SessionHost
    private let journal: FileHandle
    private let wake: AsyncStream<Void>.Continuation
    private var worker: Task<Void, Never>?
    private var fed = 0
    private var failure: (any Error)?
    private var finished = false

    /// Opens `recording` (state `.recording`) for recording or finishing. An existing journal and
    /// audio are picked up from the last checkpoint, with the recording's word list. `config`
    /// replaces the mode's settings and the word list (for measurements).
    public static func open(
        _ recording: Recording, store: RecordingStore, engines: Engines, mode: Mode, config: CoreConfig? = nil
    ) async throws -> LiveRecording {
        let audio = try AppendableAudioFile(url: store.analysisURL(for: recording.id))
        let journalURL = store.journalURL(for: recording.id)
        let text = (try? String(contentsOf: journalURL, encoding: .utf8)) ?? ""
        let state = readJournal(text: text)
        let resume = state.checkpoint == nil ? nil : state
        if resume == nil {
            // Nothing to keep: start the journal (and the transcription) over.
            try Data().write(to: journalURL)
        }
        let host = try SessionHost(
            asr: engines.asr, vad: engines.vad, speakers: engines.speakers,
            config: config ?? (mode == .record ? liveConfig() : importConfig()).with(wordList: recording.wordList ?? []),
            source: audio, resume: resume,
            liveBacklogLimit: mode == .record ? liveBacklogLimit : nil)
        let journal = try FileHandle(forWritingTo: journalURL)
        try journal.seekToEnd()
        let live = LiveRecording(
            recording: recording, store: store, audio: audio, host: host, journal: journal,
            fed: Int(resume?.checkpoint?.resumeSample ?? 0))
        await live.start()
        return live
    }

    private init(
        recording: Recording, store: RecordingStore, audio: AppendableAudioFile, host: SessionHost,
        journal: FileHandle, fed: Int
    ) {
        self.recording = recording
        self.store = store
        self.audio = audio
        self.host = host
        self.journal = journal
        self.fed = fed
        (events, output) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        worker = nil
        pendingWakeups = wakeups
    }

    private var pendingWakeups: AsyncStream<Void>?

    private func start() {
        guard let wakeups = pendingWakeups else { return }
        pendingWakeups = nil
        worker = Task { await self.follow(wakeups) }
        // Audio from before a crash is transcribed right away.
        wake.yield()
        updateStatus(level: 0)
    }

    /// Work done so far, for measurements.
    public func stats() async -> SessionHost.Stats { await host.stats }

    /// Stops following the recording without finishing it, as a crash would (for tests).
    func abandon() async {
        finished = true
        wake.finish()
        await worker?.value
        try? journal.close()
    }

    /// Everything final so far plus the live text, in time order.
    public func transcript() async -> Transcript { await host.transcript() }

    /// Adds captured audio (16 kHz mono).
    public func append(_ samples: [Float]) throws {
        guard !finished else { return }
        try audio.append(samples)
        updateStatus(level: Self.level(samples))
        wake.yield()
    }

    /// Records whatever `capture` delivers until it ends, then returns. A capture error is thrown;
    /// the audio up to it is kept.
    public func record(from capture: AsyncThrowingStream<[Float], Error>) async throws {
        for try await chunk in capture {
            try append(chunk)
        }
    }

    /// Ends the recording: transcribes what is left, saves the transcript and the audio for
    /// playback, and marks the recording ready.
    public func finish() async throws -> Recording {
        finished = true
        wake.finish()
        await worker?.value
        if let failure { throw failure }
        try await catchUp()
        let output = output
        await host.onSpeakerProgress { output.yield(.speakers($0)) }
        try await handle(host.finish())
        let transcript = await host.transcript()
        try await store.saveTranscript(transcript, for: recording.id)
        try AudioEncoder.encodeAAC(audio, to: store.audioURL(for: recording))
        recording.duration = audio.duration
        recording.wordCount = Int(transcriptWordCount(transcript: transcript))
        recording.state = .ready
        try await store.save(recording)
        try? journal.close()
        try? FileManager.default.removeItem(at: store.journalURL(for: recording.id))
        updateStatus(level: 0)
        output.finish()
        return recording
    }

    private func follow(_ wakeups: AsyncStream<Void>) async {
        for await _ in wakeups {
            do {
                try await catchUp()
            } catch {
                failure = error
                output.yield(.failed(error))
                return
            }
        }
    }

    /// Hands the core all audio recorded so far, in steps.
    private func catchUp() async throws {
        while fed < audio.sampleCount {
            let events = try await host.feed(upTo: min(audio.sampleCount, fed + Self.step))
            fed = await host.fed
            try await handle(events)
            updateStatus(level: status.level)
        }
    }

    private func handle(_ events: [TranscriptEvent]) async throws {
        var finalized = false
        for event in events {
            if case .finalized(let segment) = event {
                try journal.write(contentsOf: Data(journalSegmentLine(segment: segment).utf8))
                finalized = true
            }
            output.yield(.transcript(event))
        }
        if finalized {
            try journal.write(contentsOf: Data(journalCheckpointLine(checkpoint: await host.checkpoint()).utf8))
        }
    }

    private func updateStatus(level: Float) {
        let recorded = audio.sampleCount
        status = Status(
            duration: Double(recorded) / 16_000, backlog: Double(max(recorded - fed, 0)) / 16_000, level: level)
        maxBacklog = max(maxBacklog, status.backlog)
        output.yield(.status(status))
    }

    /// RMS on a decibel scale from -60 dBFS (0) to 0 dBFS (1).
    static func level(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(max((db + 60) / 60, 0), 1)
    }
}
