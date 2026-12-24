import AVFoundation
import os
#if os(iOS)
import CallKit
#endif

/// The system took the microphone during a recording, or gave it back (ADR 0011).
public enum AudioInterruption: Equatable, Sendable {
    /// Why the system took it.
    public enum Cause: Equatable, Sendable {
        /// A phone or FaceTime call.
        case call
        /// Another app's audio (Siri, an alarm, another recorder).
        case otherApp
        /// No app: the built-in microphone muted (an iPad's cover closed), or its route gone.
        case unavailable
    }

    /// The capture has stopped. Sent again with `.call` when a call shows up only after the
    /// microphone was taken (CallKit may learn of an incoming call a moment later).
    case began(Cause)
    /// It is over; `shouldResume` is the system's advice to go on by itself.
    case ended(shouldResume: Bool)
}

/// The app's audio session on iOS (ADR 0011): `.playAndRecord`, with headsets as the microphone
/// and playback on the loudspeaker. It is active while a recording or playback runs, and
/// reports interruptions. The Mac has no audio session: there all of it does nothing.
public final class AudioSession: @unchecked Sendable {
    public static let shared = AudioSession()

    public enum Use: Hashable, Sendable { case recording, playback }

    private struct State {
        var uses: Set<Use> = []
        var observing = false
        /// The system took the session, and has not advised on resuming yet.
        var interrupted = false
        var listeners: [UUID: AsyncStream<AudioInterruption>.Continuation] = [:]
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    #if os(iOS)
    /// With or without the system's processing of the microphone (gain, noise reduction):
    /// `.default` or `.measurement`, chosen by WER on iPhone recordings (ADR 0011).
    public var mode: AVAudioSession.Mode = .default
    /// Read on the main queue only, where CallKit updates it.
    private let calls = CXCallObserver()
    private let callWatch = CallWatch()
    private static let log = Logger(subsystem: "biz.simplon.notetaker", category: "audio")
    private static let options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .defaultToSpeaker]
    #endif

    init() {}

    /// `use` starts: the session is set up and made active, if it wasn't.
    public func begin(_ use: Use) throws {
        #if os(iOS)
        observe()
        // Set up once per activation: changing the category while a recording runs would
        // interrupt its input.
        if state.withLockUnchecked({ $0.uses.isEmpty }) {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: mode, options: Self.options)
            try session.setActive(true)
            state.withLockUnchecked { $0.interrupted = false }
        }
        state.withLockUnchecked { _ = $0.uses.insert(use) }
        #endif
    }

    /// `use` has stopped: once nothing uses the session, it goes inactive and other apps' audio
    /// may continue. Ending a use that has not begun does nothing.
    public func end(_ use: Use) {
        #if os(iOS)
        let idle = state.withLockUnchecked { s in
            s.uses.remove(use) != nil && s.uses.isEmpty
        }
        if idle { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        #endif
    }

    /// Makes the session active again after an interruption, before the capture goes on.
    ///
    /// An app in the background may not take the sound for itself, not even when the system has
    /// just advised it to resume after a call (`cannotInterruptOthers`). There it shares the
    /// sound with other apps instead, until the recording ends: ``begin(_:)`` sets up the next.
    public func reactivate() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            let shared = try Self.activate({ try session.setActive(true) }, sharing: {
                try session.setCategory(.playAndRecord, mode: mode, options: Self.options.union(.mixWithOthers))
            })
            if shared { Self.log.notice("Active again in the background, sharing the sound with other apps") }
        } catch {
            // The next try, maybe with the app in front, asks for the sound alone again.
            if Self.refusedInBackground(error) {
                try? session.setCategory(.playAndRecord, mode: mode, options: Self.options)
            }
            throw error
        }
        state.withLockUnchecked { $0.interrupted = false }
        #endif
    }

    #if os(iOS)
    /// Runs `activate`; if that is refused because the app is in the background, runs `sharing`
    /// and tries once more. Returns whether it shares the sound now.
    static func activate(_ activate: () throws -> Void, sharing: () throws -> Void) throws -> Bool {
        do {
            try activate()
            return false
        } catch where refusedInBackground(error) {
            try sharing()
            try activate()
            return true
        }
    }

    static func refusedInBackground(_ error: Error) -> Bool {
        AVAudioSession.ErrorCode(rawValue: (error as NSError).code) == .cannotInterruptOthers
    }

    /// The capture couldn't go on because the hardware was taken before the system said so:
    /// reported as an interruption (the system's own, if it follows, says better why). On the
    /// main queue.
    func taken() {
        state.withLockUnchecked { $0.interrupted = true }
        send(.began(calls.calls.contains { !$0.hasEnded } ? .call : .unavailable))
    }
    #endif

    /// The interruptions from now on, until the stream is no longer read.
    public func interruptions() -> AsyncStream<AudioInterruption> {
        let (stream, continuation) = AsyncStream<AudioInterruption>.makeStream()
        let id = UUID()
        state.withLockUnchecked { $0.listeners[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLockUnchecked { _ = $0.listeners.removeValue(forKey: id) }
        }
        #if os(iOS)
        observe()
        #endif
        return stream
    }

    private func send(_ interruption: AudioInterruption) {
        for listener in state.withLockUnchecked({ Array($0.listeners.values) }) { listener.yield(interruption) }
    }

    #if os(iOS)
    private func observe() {
        let first = state.withLockUnchecked { s in
            defer { s.observing = true }
            return !s.observing
        }
        guard first else { return }
        let center = NotificationCenter.default
        // Handled on the main queue, where CallKit's list of calls is kept, without making the
        // posting thread wait for it.
        _ = center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) {
            [weak self] note in
            // Only the system's deactivation is an interruption; our own `end` is not.
            guard let context = note.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext,
                  context.source == .system else { return }
            let reason = context.interruptionContext?.reason
            let byApp = context.interruptionContext != nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.state.withLockUnchecked { $0.interrupted = true }
                self.send(.began(self.cause(byApp: byApp, reason: reason)))
            }
        }
        _ = center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification, object: nil, queue: nil) {
            [weak self] note in
            let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
            let shouldResume = context?.recommendation == .shouldResume
            DispatchQueue.main.async {
                guard let self else { return }
                self.state.withLockUnchecked { $0.interrupted = false }
                self.send(.ended(shouldResume: shouldResume))
            }
        }
        callWatch.changed = { [weak self] call in
            guard let self, !call.hasEnded, self.state.withLockUnchecked({ $0.interrupted }) else { return }
            self.send(.began(.call))
        }
        calls.setDelegate(callWatch, queue: .main)
    }

    /// Why the system took the session. `interruptionContext` is there only when another app's
    /// session took it.
    private func cause(byApp: Bool, reason: AVAudioSession.InterruptionReason?) -> AudioInterruption.Cause {
        if calls.calls.contains(where: { !$0.hasEnded }) { return .call }
        guard byApp, let reason else { return .unavailable }
        switch reason {
        case .builtInMicMuted, .routeDisconnected: return .unavailable
        default: return .otherApp
        }
    }

    /// Tells of calls that start while the microphone is taken.
    private final class CallWatch: NSObject, CXCallObserverDelegate, @unchecked Sendable {
        var changed: ((CXCall) -> Void)?

        func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
            changed?(call)
        }
    }
    #endif
}
