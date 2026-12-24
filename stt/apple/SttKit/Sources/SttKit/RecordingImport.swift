import Foundation

/// Decodes and transcribes a recording added to the store, and saves the transcript.
public enum RecordingImport {
    public enum Event: Sendable {
        /// Share done, 0...1.
        case progress(Double)
        case transcript(TranscriptEvent)
        case finished(Recording)
    }

    /// Share of the progress bar for decoding; it is much faster than transcribing.
    static let decodeShare = 0.04

    /// Where an import's time went, for measurements (the app's measuring mode).
    public struct Timing: Sendable, Equatable {
        /// Decoding the file to 16 kHz.
        public var decodeSeconds = 0.0
        /// Transcribing, from the decoded audio to the final transcript, without the wait for
        /// the speakers after it.
        public var transcriptionSeconds = 0.0
        /// The speaker pass's own time (alongside transcription).
        public var speakerSeconds = 0.0
        /// Waiting for the speaker pass after the transcription was done.
        public var speakerWaitSeconds = 0.0
        /// The host's counts and engine times.
        public var stats = SessionHost.Stats()

        public init() {}
    }

    /// The settings a recording is imported with: the import settings, with its applied words
    /// and its language.
    static func config(for recording: Recording) -> CoreConfig {
        importConfig().with(wordList: recording.applied ?? [], language: recording.spokenLanguage)
    }

    /// - Parameters:
    ///   - config: replaces the import settings, the recording's word list and its language (for
    ///     measurements).
    ///   - vocabulary: the recording's words, which may change while it is imported (ADR 0010).
    ///     They become its applied words at the start (an import starts from scratch); the words
    ///     added meanwhile are saved as its ``Recording/midway`` words.
    ///   - timing: told where the time went, once the transcript is saved (measurements).
    public static func run(
        _ recording: Recording, store: RecordingStore, engines: Engines, config: CoreConfig? = nil,
        vocabulary: VocabularyFeed? = nil, timing: (@Sendable (Timing) -> Void)? = nil
    ) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var recording = recording
                do {
                    if let vocabulary {
                        let terms = vocabulary.terms
                        recording.applied = terms.isEmpty ? nil : terms
                        recording.midway = nil
                        recording = try await store.save(recording)
                    }
                    let analysis = store.analysisURL(for: recording.id)
                    var times = Timing()
                    let decoding = ContinuousClock.now
                    try await AudioDecoder.decode(store.audioURL(for: recording), to: analysis) { p in
                        continuation.yield(.progress(decodeShare * p))
                    }
                    times.decodeSeconds = (ContinuousClock.now - decoding).seconds
                    let audio = try RawAudioFile(url: analysis)
                    recording.duration = audio.duration
                    recording = try await store.save(recording)
                    let transcribing = ContinuousClock.now
                    for try await event in FileTranscription.transcribe(
                        audio, asr: engines.asr, vad: engines.vad, speakers: engines.speakers,
                        config: config ?? Self.config(for: recording), vocabulary: vocabulary) {
                        switch event {
                        case .progress(let p): continuation.yield(.progress(decodeShare + (1 - decodeShare) * p))
                        case .transcript(let e): continuation.yield(.transcript(e))
                        case .finished(let transcript, let stats):
                            times.stats = stats
                            times.speakerSeconds = stats.speakerPassSeconds
                            times.speakerWaitSeconds = stats.diarizationSeconds
                            times.transcriptionSeconds = (ContinuousClock.now - transcribing).seconds - stats.diarizationSeconds
                            timing?(times)
                            try await store.saveTranscript(transcript, for: recording.id)
                            recording.wordCount = Int(transcriptWordCount(transcript: transcript))
                            if let vocabulary {
                                let midway = vocabulary.midway
                                recording.midway = midway.isEmpty ? nil : midway
                            }
                        }
                    }
                    recording.state = .ready
                    recording.failure = nil
                    recording = try await store.save(recording)
                    continuation.yield(.finished(recording))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError()) // stays .importing: resumed later
                } catch {
                    recording.state = .failed
                    recording.failure = error.localizedDescription
                    recording = (try? await store.save(recording)) ?? recording
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
