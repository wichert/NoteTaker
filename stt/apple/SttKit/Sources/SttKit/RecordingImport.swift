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

    /// - Parameter config: replaces the import settings and the recording's word list (for
    ///   measurements).
    public static func run(
        _ recording: Recording, store: RecordingStore, engines: Engines, config: CoreConfig? = nil
    ) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var recording = recording
                do {
                    let analysis = store.analysisURL(for: recording.id)
                    try await AudioDecoder.decode(store.audioURL(for: recording), to: analysis) { p in
                        continuation.yield(.progress(decodeShare * p))
                    }
                    let audio = try MappedAudioFile(url: analysis)
                    recording.duration = audio.duration
                    recording = try await store.save(recording)
                    for try await event in FileTranscription.transcribe(
                        audio, asr: engines.asr, vad: engines.vad, speakers: engines.speakers,
                        config: config ?? importConfig().with(wordList: recording.wordList ?? [])) {
                        switch event {
                        case .progress(let p): continuation.yield(.progress(decodeShare + (1 - decodeShare) * p))
                        case .transcript(let e): continuation.yield(.transcript(e))
                        case .finished(let transcript, _):
                            try await store.saveTranscript(transcript, for: recording.id)
                            recording.wordCount = Int(transcriptWordCount(transcript: transcript))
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
