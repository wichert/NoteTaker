import Foundation

/// Progress and results of transcribing a finished recording.
public enum FileTranscriptionEvent: Sendable {
    /// Share of the audio done, 0...1.
    case progress(Double)
    case transcript(TranscriptEvent)
    /// The whole transcript, once everything is final.
    case finished(Transcript, SessionHost.Stats)
}

public enum FileTranscription {
    /// Audio handed to the core per step. Large enough to keep the engines busy, small enough for
    /// smooth progress and quick cancellation.
    public static let stepSeconds = 30

    /// Transcribes `audio` with the import settings (voice activity segments, final pass only).
    public static func transcribe(
        _ audio: any AudioSource, asr: any AsrEngine, vad: any VoiceActivityDetector,
        config: CoreConfig = importConfig()
    ) -> AsyncThrowingStream<FileTranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let host = try SessionHost(asr: asr, vad: vad, config: config, source: audio)
                    let total = audio.sampleCount
                    let step = stepSeconds * 16_000
                    continuation.yield(.progress(0))
                    var end = 0
                    while end < total {
                        end = min(end + step, total)
                        for event in try await host.feed(upTo: end) { continuation.yield(.transcript(event)) }
                        continuation.yield(.progress(Double(end) / Double(max(total, 1))))
                    }
                    for event in try await host.finish() { continuation.yield(.transcript(event)) }
                    continuation.yield(.finished(await host.transcript(), await host.stats))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
