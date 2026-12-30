import os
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

    /// Share of the progress bar for transcribing when speakers are told apart alongside it.
    static let transcribeShare = 0.6

    /// Transcribes `audio` with the import settings (voice activity segments, final pass only) and,
    /// with a speaker engine, tells the speakers apart at the same time.
    /// - Parameter vocabulary: words that may change while this runs (ADR 0010). Its words are
    ///   read before each step and replace the configuration's list from then on; at the end,
    ///   its ``VocabularyFeed/midway`` gets the words added meanwhile.
    public static func transcribe(
        _ audio: any AudioSource, asr: any AsrEngine, vad: any VoiceActivityDetector,
        speakers: (any SpeakerEngine)? = nil, config: CoreConfig = importConfig(),
        vocabulary: VocabularyFeed? = nil
    ) -> AsyncThrowingStream<FileTranscriptionEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let host = try SessionHost(
                        asr: asr, vad: vad, speakers: speakers, config: config, source: audio)
                    let share = speakers != nil && config.speakers ? transcribeShare : 1
                    let parts = OSAllocatedUnfairLock(initialState: (transcribed: 0.0, speakers: 0.0))
                    // Two tasks report. Sent under the lock, or the older of two values could come last.
                    let report: @Sendable () -> Void = {
                        parts.withLock {
                            _ = continuation.yield(.progress(share * $0.transcribed + (1 - share) * $0.speakers))
                        }
                    }
                    if share < 1 {
                        await host.onSpeakerProgress { p in
                            parts.withLock { $0.speakers = max($0.speakers, p) }
                            report()
                        }
                        await host.startDiarization()
                    }
                    let total = audio.sampleCount
                    let step = stepSeconds * 16_000
                    report()
                    // The feed's words before the first step too: they may have changed since
                    // `config` was made. The same words change nothing.
                    var seen: Int?
                    func follow() async {
                        guard let vocabulary else { return }
                        let (terms, version) = vocabulary.snapshot()
                        guard version != seen else { return }
                        seen = version
                        await host.setVocabulary(terms.map(\.term))
                    }
                    var end = 0
                    var index = 0
                    while end < total {
                        await follow()
                        end = min(end + step, total)
                        for event in try await host.feed(upTo: end) { continuation.yield(.transcript(event)) }
                        let done = Double(end) / Double(max(total, 1))
                        parts.withLock { $0.transcribed = done }
                        report()
                        vocabulary?.afterStep?(index)
                        index += 1
                    }
                    await follow()
                    for event in try await host.finish() { continuation.yield(.transcript(event)) }
                    let transcript = await host.transcript()
                    vocabulary?.midway = MidwayTerm.midway(await host.vocabulary(), in: transcript)
                    continuation.yield(.finished(transcript, await host.stats))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
