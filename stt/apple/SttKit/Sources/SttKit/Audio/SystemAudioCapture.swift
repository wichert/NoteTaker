import AudioToolbox
import CoreAudio
import Foundation
import os

public enum SystemAudioError: LocalizedError, Equatable {
    /// The Mac's sound could not be tapped (Core Audio status in `code`).
    case unavailable(OSStatus)

    public var errorDescription: String? {
        String(localized: "Het geluid van deze Mac kan niet worden opgenomen.", bundle: .module)
    }
}

#if os(macOS)
// Core Audio process taps exist only on macOS: iOS lets no app record what others play (ADR 0011).
/// Everything this Mac plays, except Note Taker itself, as 16 kHz mono chunks: the other side of
/// an online meeting.
///
/// A Core Audio process tap on all output, read through a private aggregate device that runs on
/// the default output device's clock. When the output device changes (AirPods connect), the
/// aggregate device is made again on the new one and the stream simply continues.
///
/// The first use asks for the "system audio recording" permission (`NSAudioCaptureUsageDescription`).
/// Without it, the tap delivers silence.
public final class SystemAudioCapture: AudioCapture, @unchecked Sendable {
    private struct State {
        var tap = AudioObjectID(kAudioObjectUnknown)
        var tapUID = ""
        var tapChannels = 2
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var proc: AudioDeviceIOProcID?
        var downsampler: Downsampler?
        var continuation: AsyncThrowingStream<[Float], Error>.Continuation?
        var paused = false
        var listener: AudioObjectPropertyListenerBlock?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    /// Where the audio callbacks run.
    private let io = DispatchQueue(label: "SystemAudioCapture.io", qos: .userInteractive)
    /// Where device changes are handled.
    private let control = DispatchQueue(label: "SystemAudioCapture.control")

    private static func defaultOutputAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    public init() {}

    public func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .unbounded)
        state.withLockUnchecked { $0.continuation = continuation }
        do {
            try makeTap()
            try makeDevice()
        } catch {
            stop()
            throw error
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
        state.withLockUnchecked { $0.listener = listener }
        var address = Self.defaultOutputAddress()
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    public func pause() {
        state.withLockUnchecked { $0.paused = true }
        destroyDevice()
    }

    public func resume() throws {
        state.withLockUnchecked { $0.paused = false }
        destroyDevice()
        try makeDevice()
    }

    public func stop() {
        if let listener = state.withLockUnchecked({ s in defer { s.listener = nil }; return s.listener }) {
            var address = Self.defaultOutputAddress()
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener)
        }
        destroyDevice()
        let (tap, continuation) = state.withLockUnchecked { s in
            defer { s.tap = AudioObjectID(kAudioObjectUnknown); s.continuation = nil }
            return (s.tap, s.continuation)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        continuation?.finish()
    }

    // MARK: - Tap and device

    private func makeTap() throws {
        let own = Self.ownProcessObject()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: own.map { [$0] } ?? [])
        description.uuid = UUID()
        description.name = "Notulist"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != kAudioObjectUnknown else { throw SystemAudioError.unavailable(status) }
        state.withLockUnchecked {
            $0.tap = tap
            $0.tapUID = description.uuid.uuidString
        }
    }

    /// The tap's format now: it follows the output device (AirPods run at another rate than the
    /// built-in speakers).
    private func readFormat() throws {
        let tap = state.withLockUnchecked { $0.tap }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &format)
        guard status == noErr, format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            throw SystemAudioError.unavailable(status)
        }
        let current = state.withLockUnchecked { $0.downsampler?.sampleRate }
        let downsampler = current == format.mSampleRate ? nil : Downsampler(sampleRate: format.mSampleRate)
        state.withLockUnchecked {
            $0.tapChannels = Int(format.mChannelsPerFrame)
            if let downsampler { $0.downsampler = downsampler }
        }
    }

    /// A private aggregate device with the tap, on the default output device's clock, and its
    /// audio callback started.
    private func makeDevice() throws {
        let tapUID = state.withLockUnchecked { $0.tapUID }
        guard !tapUID.isEmpty else { throw SystemAudioError.unavailable(kAudioHardwareBadObjectError) }
        let output = try Self.defaultOutputUID()
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Notulist",
            kAudioAggregateDeviceUIDKey: "nl.notulist.tap.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: output,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapUID]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else { throw SystemAudioError.unavailable(status) }
        do {
            try readFormat()
        } catch {
            AudioHardwareDestroyAggregateDevice(aggregate)
            throw error
        }
        var proc: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, io) { [weak self] _, input, _, _, _ in
            self?.process(input)
        }
        guard status == noErr, let proc else {
            AudioHardwareDestroyAggregateDevice(aggregate)
            throw SystemAudioError.unavailable(status)
        }
        state.withLockUnchecked {
            $0.aggregate = aggregate
            $0.proc = proc
        }
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else {
            destroyDevice()
            throw SystemAudioError.unavailable(status)
        }
    }

    private func destroyDevice() {
        let (aggregate, proc) = state.withLockUnchecked { s in
            defer { s.aggregate = AudioObjectID(kAudioObjectUnknown); s.proc = nil }
            return (s.aggregate, s.proc)
        }
        guard aggregate != kAudioObjectUnknown else { return }
        if let proc {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        AudioHardwareDestroyAggregateDevice(aggregate)
    }

    /// The default output device changed: follow it.
    private func outputChanged() {
        guard state.withLockUnchecked({ $0.continuation != nil && !$0.paused }) else { return }
        destroyDevice()
        do {
            try makeDevice()
        } catch {
            let continuation = state.withLockUnchecked { $0.continuation }
            continuation?.finish(throwing: error)
            // Not from within the listener itself, which `stop()` removes.
            DispatchQueue.global().async { self.stop() }
        }
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        let (downsampler, continuation, channels) = state.withLockUnchecked {
            ($0.downsampler, $0.continuation, $0.tapChannels)
        }
        guard let downsampler, let continuation else { return }
        // With the built-in speakers the input is the tap's one stereo buffer. An output device
        // with inputs of its own (AirPods) is expected to list those first: take the buffers from
        // the end that hold the tap's channels.
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        var count = 0, taken = 0
        for buffer in buffers.reversed() where taken < channels {
            taken += Int(buffer.mNumberChannels)
            count += 1
        }
        guard let last = buffers.last, last.mNumberChannels > 0 else { return }
        let frames = Int(last.mDataByteSize) / (MemoryLayout<Float>.size * Int(last.mNumberChannels))
        let samples = downsampler.convert(input, frames: frames, lastBuffers: count)
        if !samples.isEmpty { continuation.yield(samples) }
    }

    // MARK: - Lookups

    /// This process as a Core Audio process object, so the tap leaves out our own playback.
    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func defaultOutputUID() throws -> String {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var output = defaultOutputAddress()
        var status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &output, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { throw SystemAudioError.unavailable(status) }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid)
        guard status == noErr, let uid else { throw SystemAudioError.unavailable(status) }
        return uid.takeRetainedValue() as String
    }
}
#endif
