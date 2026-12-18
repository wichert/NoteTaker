import AVFoundation
import os

public enum MicrophoneError: LocalizedError, Equatable {
    /// No input device, or it delivers no audio format.
    case noInput

    public var errorDescription: String? {
        switch self {
        case .noInput: String(localized: "Er is geen microfoon gevonden.", bundle: .module)
        }
    }
}

/// The default input device as 16 kHz mono chunks, whatever its own rate and channels.
///
/// When the input changes during a recording (a headset is plugged in or AirPods connect), the
/// capture follows the new device and the stream simply continues. On iOS it uses the app's
/// ``AudioSession``; when the system takes the microphone (a call), it stands still like a pause
/// until ``resume()``.
public final class MicrophoneCapture: @unchecked Sendable {
    public enum Permission: Sendable { case granted, denied, undetermined }

    public static var permission: Permission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
    }

    /// Asks once (the system shows its own prompt); later calls return the answer given.
    public static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    private struct State {
        var downsampler: Downsampler?
        var continuation: AsyncThrowingStream<[Float], Error>.Continuation?
        var observers: [NSObjectProtocol] = []
        var paused = false
    }

    private let engine = AVAudioEngine()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init() {}

    /// Starts capturing. The stream ends when ``stop()`` is called, or with an error when the
    /// microphone goes away and no other input takes its place.
    public func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .unbounded)
        state.withLockUnchecked { $0.continuation = continuation }
        // On iOS the input exists only once the session is active.
        try AudioSession.shared.begin(.recording)
        do {
            try installTap()
            engine.prepare()
            try engine.start()
        } catch {
            state.withLockUnchecked { $0.continuation = nil }
            AudioSession.shared.end(.recording)
            throw error
        }
        // On the main queue, where pause, resume and stop are called (the app's model is on the
        // main actor): one engine operation at a time. Handed over, so the engine's own thread
        // doesn't wait for the main thread.
        var observers = [NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in DispatchQueue.main.async { self?.restart() } }]
        #if os(iOS)
        // The system took the session (a call): the engine has stopped. Stand still, so a
        // configuration change meanwhile doesn't try to start it again.
        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil
        ) { [weak self] note in
            // At once, on the posting thread: a configuration change already handed to the main
            // queue then finds it paused.
            let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
            if context?.source == .system { self?.state.withLockUnchecked { $0.paused = true } }
        })
        #endif
        state.withLockUnchecked { $0.observers = observers }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    /// Stops taking audio from the microphone (the system's microphone indicator goes off) without
    /// ending the stream.
    public func pause() {
        state.withLockUnchecked { $0.paused = true }
        engine.stop()
    }

    /// Takes audio again, from whatever the input device is now.
    public func resume() throws {
        // After an interruption the session must be made active again.
        try AudioSession.shared.reactivate()
        // Not paused first: a configuration change right after the start must restart it.
        state.withLockUnchecked { $0.paused = false }
        do {
            engine.inputNode.removeTap(onBus: 0)
            try installTap()
            engine.prepare()
            try engine.start()
        } catch {
            // Still paused, as the app shows it.
            state.withLockUnchecked { $0.paused = true }
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            throw error
        }
    }

    public func stop() {
        let (continuation, observers) = state.withLockUnchecked { s in
            defer { s.continuation = nil; s.observers = []; s.downsampler = nil }
            return (s.continuation, s.observers)
        }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        if continuation != nil { AudioSession.shared.end(.recording) }
        continuation?.finish()
    }

    private func installTap() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, let downsampler = Downsampler(sampleRate: format.sampleRate)
        else { throw MicrophoneError.noInput }
        state.withLockUnchecked { $0.downsampler = downsampler }
        // About 100 ms per callback at any device rate.
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        try input.installAudioTap(onBus: 0, bufferSize: frames, format: format) { [weak self] buffer, _ in
            // The tap's buffer is read-only; the downsampler reads a copy (100 ms, cheap).
            self?.process(AVAudioPCMBuffer(copying: buffer))
        }
    }

    /// The input device changed: the engine has stopped. Pick up the new device's format.
    private func restart() {
        // While paused, `resume()` picks up the new device.
        guard state.withLockUnchecked({ $0.continuation != nil && !$0.paused }) else { return }
        engine.inputNode.removeTap(onBus: 0)
        do {
            try installTap()
            engine.prepare()
            try engine.start()
        } catch {
            #if os(iOS)
            // A call took the hardware before its interruption reached us: that is a pause, not
            // the end of the recording. The app is told, so it shows the pause and resumes it.
            if Self.sessionTaken(error) {
                state.withLockUnchecked { $0.paused = true }
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                AudioSession.shared.taken()
                return
            }
            #endif
            let continuation = state.withLockUnchecked { $0.continuation }
            continuation?.finish(throwing: error)
            stop()
        }
    }

    #if os(iOS)
    /// Whether starting failed because another app (a call) has the audio hardware now. An
    /// iPhone or iPad always has a microphone: one without a format is one taken.
    static func sessionTaken(_ error: Error) -> Bool {
        if error as? MicrophoneError == .noInput { return true }
        let code = AVAudioSession.ErrorCode(rawValue: (error as NSError).code)
        return [.insufficientPriority, .cannotStartRecording, .cannotInterruptOthers, .isBusy, .siriIsRecording].contains(code)
    }
    #endif

    private func process(_ buffer: AVAudioPCMBuffer) {
        let (downsampler, continuation) = state.withLockUnchecked { ($0.downsampler, $0.continuation) }
        guard let downsampler, let continuation, buffer.frameLength > 0 else { return }
        let samples = downsampler.convert(buffer.audioBufferList, frames: Int(buffer.frameLength))
        if !samples.isEmpty { continuation.yield(samples) }
    }
}
