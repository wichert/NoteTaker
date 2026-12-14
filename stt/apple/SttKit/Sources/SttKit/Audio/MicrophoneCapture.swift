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
        var converter: AVAudioConverter?
        var continuation: AsyncThrowingStream<[Float], Error>.Continuation?
        var observer: NSObjectProtocol?
        var paused = false
    }

    private let engine = AVAudioEngine()
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private static let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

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
            defer { s.continuation = nil; s.observer = nil; s.converter = nil }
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
        guard format.sampleRate > 0, format.channelCount > 0,
              let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: Self.target)
        else { throw MicrophoneError.noInput }
        state.withLockUnchecked { $0.converter = converter }
        // About 100 ms per callback at any device rate.
        let frames = AVAudioFrameCount(format.sampleRate / 10)
        try input.installAudioTap(onBus: 0, bufferSize: frames, format: format) { [weak self] buffer, _ in
            // The tap's buffer is read-only; the conversion below wants its own (100 ms, cheap).
            self?.process(AVAudioPCMBuffer(copying: buffer), mono: mono)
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

    private func process(_ buffer: AVAudioPCMBuffer, mono: AVAudioFormat) {
        let (converter, continuation) = state.withLockUnchecked { ($0.converter, $0.continuation) }
        guard let converter, let continuation, buffer.frameLength > 0,
              let channels = buffer.floatChannelData,
              let down = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength)
        else { return }
        // Average the channels into one.
        let n = Int(buffer.frameLength), count = Int(buffer.format.channelCount)
        let out = down.floatChannelData![0]
        for i in 0..<n {
            var sum: Float = 0
            for c in 0..<count { sum += channels[c][i] }
            out[i] = sum / Float(count)
        }
        down.frameLength = buffer.frameLength
        let capacity = AVAudioFrameCount(Double(n) * 16_000 / mono.sampleRate) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return down
        }
        guard error == nil, converted.frameLength > 0 else { return }
        continuation.yield(Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength))))
    }
}
