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
    /// audio are picked up from the last checkpoint, with the recording's applied words and its
    /// language. `config` replaces the mode's settings, the word list and the language (for
    /// measurements).
    /// `space` is checked every minute while recording; see ``RecordingError/diskFull``.
    /// `vocabulary` is the recording's word list now (ADR 0010), when it may differ from the one
    /// the recording started with or the journal has: a change a crash lost is made again, from
    /// the first utterance not transcribed yet.
    public static func open(
        _ recording: Recording, store: RecordingStore, engines: Engines, mode: Mode, config: CoreConfig? = nil,
        space: DiskSpace = .system, vocabulary: [WordListTerm]? = nil
    ) async throws -> LiveRecording {
        let audio = try AppendableAudioFile(url: store.analysisURL(for: recording.id))
        let journalURL = store.journalURL(for: recording.id)
        let text = try repairJournal(at: journalURL)
        let state = readJournal(text: text)
        // A checkpoint past the end of the audio (the audio's last part never reached the disk)
        // cannot be resumed from: transcribe the audio that is there from the start.
        let usable = state.checkpoint.map { Int($0.resumeSample) <= audio.sampleCount } ?? false
        let resume = usable ? state : nil
        if resume == nil {
            // Nothing to keep: start the journal (and the transcription) over.
            try Data().write(to: journalURL)
        }
        let host = try SessionHost(
            asr: engines.asr, vad: engines.vad, speakers: engines.speakers,
            config: config ?? Self.config(for: recording, mode: mode),
            source: audio, resume: resume,
            liveBacklogLimit: mode == .record ? liveBacklogLimit : nil,
            detectorState: resume?.checkpoint.flatMap { detectorState(in: text, at: $0) },
            keepsDetectorStates: true)
        // The core compares the words as a set: the same list again changes nothing.
        if let vocabulary { await host.setVocabulary(vocabulary.map(\.term)) }
        let journal = try FileHandle(forWritingTo: journalURL)
        try journal.seekToEnd()
        let live = LiveRecording(
            recording: recording, store: store, audio: audio, host: host, journal: journal,
            fed: Int(resume?.checkpoint?.resumeSample ?? 0), space: space,
            journalVocabulary: resume?.checkpoint?.vocabulary)
        await live.start()
        return live
    }

    /// The settings a recording is transcribed with: the mode's, with its applied words and its
    /// language.
    static func config(for recording: Recording, mode: Mode) -> CoreConfig {
        (mode == .record ? liveConfig() : importConfig())
            .with(wordList: recording.applied ?? [], language: recording.spokenLanguage)
    }

    private init(
        recording: Recording, store: RecordingStore, audio: AppendableAudioFile, host: SessionHost,
        journal: FileHandle, fed: Int, space: DiskSpace, journalVocabulary: [VocabularyTerm]?
    ) {
        lastJournalVocabulary = journalVocabulary
        self.space = space
        nextSpaceCheck = audio.sampleCount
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
    /// The word list the journal has last (ADR 0010 D39): a checkpoint line carries the list only
    /// when it differs, so the list is in the journal once per change.
    private var lastJournalVocabulary: [VocabularyTerm]?
    /// The worker is handing audio to the core.
    private var catchingUp = false
    private let space: DiskSpace
    /// Sample count at which free space is checked next (every minute of audio).
    private var nextSpaceCheck: Int

    /// A journal line of the host's own, before each checkpoint line: the voice activity detector's
    /// state at the checkpoint (`at`, its resume sample) as little-endian Float32s in base64.
    /// The core skips lines it doesn't know.
    struct DetectorLine: Codable {
        var type = "detector"
        var at: UInt64
        var state: String
    }

    static func detectorLine(at sample: UInt64, state: [Float]) -> String {
        let bytes = state.map(\.bitPattern.littleEndian).withUnsafeBytes { Data($0) }
        let line = DetectorLine(at: sample, state: bytes.base64EncodedString())
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try! encoder.encode(line), as: UTF8.self) + "\n"
    }

    /// The detector state stored with `checkpoint` in `journal`, if any.
    static func detectorState(in journal: String, at checkpoint: Checkpoint) -> [Float]? {
        for line in journal.split(separator: "\n").reversed() where line.contains(#""type":"detector""#) {
            guard let entry = try? JSONDecoder().decode(DetectorLine.self, from: Data(line.utf8)),
                entry.at == checkpoint.resumeSample, let bytes = Data(base64Encoded: entry.state),
                bytes.count % 4 == 0
            else { continue }
            return stride(from: 0, to: bytes.count, by: 4).map { i in
                Float(bitPattern: UInt32(littleEndian: bytes[(bytes.startIndex + i)..<(bytes.startIndex + i + 4)]
                    .withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
            }
        }
        return nil
    }

    /// The journal as written, without a last line cut off by a crash or power cut: otherwise
    /// the next line written would be glued to it and lost as well.
    static func repairJournal(at url: URL) throws -> String {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return "" }
        guard data.last != UInt8(ascii: "\n") else { return String(decoding: data, as: UTF8.self) }
        let keep = data.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? 0
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(keep))
        return String(decoding: data[..<keep], as: UTF8.self)
    }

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

    /// The settings the transcription runs with (for tests).
    func hostConfig() -> CoreConfig { host.config }

    /// Returns once all audio appended so far is transcribed (for tests).
    func drained() async {
        while !finished && (catchingUp || fed < audio.sampleCount) && failure == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Replaces the word list for what is transcribed from now on (ADR 0010): the utterances
    /// whose final text is not done yet. The app calls it as changes to the words are saved; the
    /// same words again change nothing. The next checkpoint keeps the change for a resume.
    public func setVocabulary(_ terms: [WordListTerm]) async {
        await host.setVocabulary(terms.map(\.term))
    }

    /// Stops following the recording without finishing it, as a crash would: once the audio on
    /// disk is transcribed (into the journal), nothing more is written, and the recording stays
    /// as it is (a Stop before the microphone started; tests).
    public func abandon() async {
        finished = true
        wake.finish()
        await worker?.value
        try? journal.close()
        output.finish()
    }

    /// Everything final so far plus the live text, in time order.
    public func transcript() async -> Transcript { await host.transcript() }

    /// Adds captured audio (16 kHz mono). Throws ``RecordingError/diskFull`` when the disk is
    /// (nearly) full; everything appended before stays.
    public func append(_ samples: [Float]) throws {
        guard !finished else { return }
        if audio.sampleCount >= nextSpaceCheck {
            nextSpaceCheck = audio.sampleCount + 60 * 16_000
            if space.level(at: store.folder(for: recording.id)) == .full { throw RecordingError.diskFull }
        }
        do {
            try audio.append(samples)
        } catch where error.isDiskFull {
            throw RecordingError.diskFull
        }
        updateStatus(level: Self.level(samples))
        wake.yield()
    }

    /// Puts what was recorded so far on disk now, not at the next checkpoint: the audio, then the
    /// journal, the order of a checkpoint (ADR 0011: when the app goes to the background, or on a
    /// memory warning).
    public func sync() throws {
        guard !finished else { return }
        try audio.synchronize()
        _ = fcntl(journal.fileDescriptor, F_FULLFSYNC)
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
        // Every way out ends the events, or whoever follows them waits for ever.
        defer { output.finish() }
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
        // The journal goes: keep the first segment of each word added meanwhile (ADR 0010 D7).
        // `applied` stays the start list until the words are looked for in what came before.
        let midway = MidwayTerm.midway(await host.vocabulary(), in: transcript)
        recording.midway = midway.isEmpty ? nil : midway
        try AudioEncoder.encodeAAC(audio, to: store.audioURL(for: recording))
        recording.duration = audio.duration
        recording.wordCount = Int(transcriptWordCount(transcript: transcript))
        recording.state = .ready
        recording = try await store.save(recording)
        try? journal.close()
        try? FileManager.default.removeItem(at: store.journalURL(for: recording.id))
        updateStatus(level: 0)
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
        catchingUp = true
        defer { catchingUp = false }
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
            // On disk in this order, so after a power cut a checkpoint never points past the
            // audio: the samples (fsync), then the journal lines. F_FULLFSYNC flushes the drive's
            // own cache too, audio included.
            try audio.synchronize()
            let checkpoint = await host.checkpoint()
            if let state = await host.detectorState(at: checkpoint) {
                try journal.write(contentsOf: Data(Self.detectorLine(at: checkpoint.resumeSample, state: state).utf8))
            }
            // The word list only when it changed since the last line that has it: reading the
            // journal carries it forward (ADR 0010 D39).
            var line = checkpoint
            if line.vocabulary == lastJournalVocabulary {
                line.vocabulary = nil
            } else {
                lastJournalVocabulary = line.vocabulary
            }
            try journal.write(contentsOf: Data(journalCheckpointLine(checkpoint: line).utf8))
            _ = fcntl(journal.fileDescriptor, F_FULLFSYNC)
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
