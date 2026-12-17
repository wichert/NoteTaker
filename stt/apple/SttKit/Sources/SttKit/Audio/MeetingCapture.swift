import Foundation
import os

/// An online meeting on this Mac: the microphone (the person at the Mac) and the sound the Mac
/// plays (everyone else), mixed into one 16 kHz mono stream (``AudioMixer``).
///
/// The microphone sets the pace and its errors end the stream, as for a plain recording. The
/// Mac's sound is a bonus: if it can't start or stops, the recording goes on with the
/// microphone alone. ``macSoundHeard`` says whether any of it has come in.
public final class MeetingCapture: AudioCapture, @unchecked Sendable {
    private struct State {
        var mixer = AudioMixer()
        var heard = false
        var listening: Task<Void, Never>?
    }

    private let microphone: any AudioCapture
    private let system: any AudioCapture
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init(microphone: any AudioCapture = MicrophoneCapture(), system: any AudioCapture) {
        self.microphone = microphone
        self.system = system
    }

    #if os(macOS)
    /// The Mac's sound through a Core Audio tap (``SystemAudioCapture``, macOS only).
    public convenience init(microphone: any AudioCapture = MicrophoneCapture()) {
        self.init(microphone: microphone, system: SystemAudioCapture())
    }
    #endif

    public var macSoundHeard: Bool? { state.withLockUnchecked { $0.heard } }

    public func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .unbounded)
        // The Mac's sound first, so it is waiting when the microphone's first chunk comes.
        let sound = try? system.start()
        let voice: AsyncThrowingStream<[Float], Error>
        do {
            voice = try microphone.start()
        } catch {
            system.stop()
            throw error
        }
        let listening = sound.map { sound in
            Task { [weak self] in
                // An error here only ends the Mac's sound.
                do {
                    for try await chunk in sound { self?.addSystem(chunk) }
                } catch {}
            }
        }
        state.withLockUnchecked { $0.listening = listening }
        Task { [weak self] in
            do {
                for try await chunk in voice {
                    guard let self else { break }
                    continuation.yield(self.state.withLockUnchecked { $0.mixer.mix(chunk) })
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
            self?.system.stop()
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    private func addSystem(_ chunk: [Float]) {
        let loud = chunk.contains { $0 != 0 }
        state.withLockUnchecked {
            $0.mixer.addSystem(chunk)
            if loud { $0.heard = true }
        }
    }

    public func pause() {
        microphone.pause()
        system.pause()
        state.withLockUnchecked { $0.mixer.reset() }
    }

    public func resume() throws {
        try? system.resume()
        try microphone.resume()
    }

    public func stop() {
        let listening = state.withLockUnchecked { s in
            defer { s.listening = nil }
            return s.listening
        }
        // The microphone's stream ends, and with it this one (after its last chunk).
        microphone.stop()
        system.stop()
        listening?.cancel()
    }
}
