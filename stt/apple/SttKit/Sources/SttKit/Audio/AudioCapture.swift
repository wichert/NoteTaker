import Foundation
import os

/// A source of live 16 kHz mono audio: the microphone, or a stand-in for tests.
public protocol AudioCapture: Sendable {
    /// Starts delivering chunks. The stream ends after ``stop()``.
    func start() throws -> AsyncThrowingStream<[Float], Error>
    /// Stops delivering audio for a while (nothing is recorded meanwhile).
    func pause()
    func resume() throws
    func stop()
    /// For a meeting recording: whether any sound from the Mac has come in yet. Nil otherwise.
    var macSoundHeard: Bool? { get }
}

extension AudioCapture {
    public var macSoundHeard: Bool? { nil }
}

extension MicrophoneCapture: AudioCapture {}

/// Plays samples as if they came from a microphone, in 100 ms chunks at `speed` times real time
/// (`.infinity`: as fast as they are taken). Afterwards it stays open, silent, until stopped, or
/// with `repeats` starts again: it never runs out, however late a test gets to what comes next.
public final class FakeAudioCapture: AudioCapture, @unchecked Sendable {
    private let audio: any AudioSource
    private let speed: Double
    private let repeats: Bool
    private let refusesResume: @Sendable () -> Bool
    private let lock = NSLock()
    private let flow = OSAllocatedUnfairLock(initialState: (paused: false, delivered: 0))
    private var task: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<[Float], Error>.Continuation?

    public convenience init(
        samples: [Float], speed: Double = .infinity, repeats: Bool = false,
        refusesResume: @escaping @Sendable () -> Bool = { false }
    ) {
        self.init(audio: InMemoryAudio(samples), speed: speed, repeats: repeats, refusesResume: refusesResume)
    }

    /// `audio` is read chunk by chunk: a file (``RawAudioFile``) takes no memory.
    /// `refusesResume`: whether ``resume()`` fails now, as iOS may refuse the microphone.
    public init(
        audio: any AudioSource, speed: Double = .infinity, repeats: Bool = false,
        refusesResume: @escaping @Sendable () -> Bool = { false }
    ) {
        precondition(!repeats || speed.isFinite, "endless sound needs a speed")
        self.refusesResume = refusesResume
        self.audio = audio
        self.speed = speed
        self.repeats = repeats
    }

    /// The samples delivered so far. None come after ``pause()`` returned, so this is what a
    /// recording that is paused ends up with, however far behind it is.
    public var delivered: Int { flow.withLock { $0.delivered } }

    public func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let audio = audio, speed = speed, repeats = repeats, flow = flow
        let task = Task {
            let clock = ContinuousClock()
            var next = clock.now
            var i = 0
            let count = audio.sampleCount
            while i < count, !Task.isCancelled {
                let end = min(i + 1_600, count)
                let chunk: [Float]
                do {
                    chunk = try audio.read(i..<end)
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                let isDelivered = flow.withLock {
                    guard !$0.paused else { return false }
                    continuation.yield(chunk)
                    $0.delivered += chunk.count
                    return true
                }
                guard isDelivered else {
                    try? await Task.sleep(for: .milliseconds(20))
                    next = clock.now
                    continue
                }
                i = repeats && end == count ? 0 : end
                if speed.isFinite {
                    next = next.advanced(by: .milliseconds(100) / speed)
                    try? await clock.sleep(until: next)
                } else {
                    await Task.yield()
                }
            }
        }
        lock.withLock {
            self.task = task
            self.continuation = continuation
        }
        return stream
    }

    public func pause() { flow.withLock { $0.paused = true } }
    public func resume() throws {
        if refusesResume() { throw MicrophoneError.noInput }
        flow.withLock { $0.paused = false }
    }

    public func stop() {
        let (task, continuation) = lock.withLock { () -> (Task<Void, Never>?, AsyncThrowingStream<[Float], Error>.Continuation?) in
            defer { self.task = nil; self.continuation = nil }
            return (self.task, self.continuation)
        }
        task?.cancel()
        continuation?.finish()
    }
}
