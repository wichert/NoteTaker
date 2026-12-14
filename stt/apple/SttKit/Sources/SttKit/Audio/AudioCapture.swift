import Foundation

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
/// (`.infinity`: as fast as they are taken). Afterwards it stays open, silent, until stopped.
public final class FakeAudioCapture: AudioCapture, @unchecked Sendable {
    private let samples: [Float]
    private let speed: Double
    private let lock = NSLock()
    private var paused = false
    private var task: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<[Float], Error>.Continuation?

    public init(samples: [Float], speed: Double = .infinity) {
        self.samples = samples
        self.speed = speed
    }

    public func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let samples = samples, speed = speed
        let task = Task { [weak self] in
            let clock = ContinuousClock()
            var next = clock.now
            var i = 0
            while i < samples.count, !Task.isCancelled {
                if self?.isPaused == true {
                    try? await Task.sleep(for: .milliseconds(20))
                    next = clock.now
                    continue
                }
                let end = min(i + 1_600, samples.count)
                continuation.yield(Array(samples[i..<end]))
                i = end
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

    private var isPaused: Bool { lock.withLock { paused } }
    public func pause() { lock.withLock { paused = true } }
    public func resume() throws { lock.withLock { paused = false } }

    public func stop() {
        let (task, continuation) = lock.withLock { () -> (Task<Void, Never>?, AsyncThrowingStream<[Float], Error>.Continuation?) in
            defer { self.task = nil; self.continuation = nil }
            return (self.task, self.continuation)
        }
        task?.cancel()
        continuation?.finish()
    }
}
