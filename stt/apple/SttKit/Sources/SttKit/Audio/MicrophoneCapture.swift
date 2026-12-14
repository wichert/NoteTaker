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
/// capture follows the new device and the stream simply continues.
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
        var observer: NSObjectProtocol?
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
        try installTap()
        engine.prepare()
        try engine.start()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restart() }
        state.withLockUnchecked { $0.observer = observer }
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
        state.withLockUnchecked { $0.paused = false }
        engine.inputNode.removeTap(onBus: 0)
        try installTap()
        engine.prepare()
        try engine.start()
    }

    public func stop() {
        let (continuation, observer) = state.withLockUnchecked { s in
            defer { s.continuation = nil; s.observer = nil; s.downsampler = nil }
            return (s.continuation, s.observer)
        }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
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
            let continuation = state.withLockUnchecked { $0.continuation }
            continuation?.finish(throwing: error)
            stop()
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        let (downsampler, continuation) = state.withLockUnchecked { ($0.downsampler, $0.continuation) }
        guard let downsampler, let continuation, buffer.frameLength > 0 else { return }
        let samples = downsampler.convert(buffer.audioBufferList, frames: Int(buffer.frameLength))
        if !samples.isEmpty { continuation.yield(samples) }
    }
}
