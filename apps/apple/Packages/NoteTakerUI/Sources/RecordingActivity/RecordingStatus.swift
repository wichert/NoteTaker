import Foundation

/// What a recording's status outside the app shows (ADR 0011, mockups 2e–2h): that it records or is
/// paused, and for how long; then the final pass, then that it is done. Never a title, a context or
/// any of the text: the Lock Screen is visible to anyone at the table.
///
/// This is the Live Activity's content state, so it stays small (ActivityKit allows 4 KB) and is
/// updated only when the state changes: the time is a system timer from `timerStart`.
public struct RecordingStatus: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Hashable, Sendable { case recording, paused, finishing, done }
    /// The final pass's steps: the last words (the open utterance), then the speakers. Or it
    /// stands still until the app is opened: the system gave it no more time in the background.
    public enum Step: String, Codable, Hashable, Sendable { case lastWords, speakers, waitsForApp }

    public var phase: Phase
    /// Recording or paused: recorded time = (pausedAt ?? now) - timerStart.
    public var timerStart: Date
    public var pausedAt: Date?
    /// Paused by a phone call (the line "Gepauzeerd tijdens een gesprek").
    public var pausedByCall: Bool
    /// Finishing: which step, and how far, 0...1 (nil: not known yet).
    public var step: Step?
    public var progress: Double?
    /// Done: the recording's length in seconds.
    public var duration: Double?

    public init(
        phase: Phase, timerStart: Date, pausedAt: Date? = nil, pausedByCall: Bool = false,
        step: Step? = nil, progress: Double? = nil, duration: Double? = nil
    ) {
        self.phase = phase
        self.timerStart = timerStart
        self.pausedAt = pausedAt
        self.pausedByCall = pausedByCall
        self.step = step
        self.progress = progress
        self.duration = duration
    }

    /// Recording, with `elapsed` seconds recorded so far: the timer runs on from there.
    public static func recording(elapsed: TimeInterval, now: Date = .now) -> RecordingStatus {
        RecordingStatus(phase: .recording, timerStart: now.addingTimeInterval(-elapsed))
    }

    /// Paused, with `elapsed` seconds recorded: the timer stands still at that time.
    public static func paused(elapsed: TimeInterval, byCall: Bool, now: Date = .now) -> RecordingStatus {
        RecordingStatus(phase: .paused, timerStart: now.addingTimeInterval(-elapsed), pausedAt: now, pausedByCall: byCall)
    }

    /// After Stop: the final pass's step, and how far along it is (0...1, nil: not known yet).
    public static func finishing(_ step: Step, progress: Double?, now: Date = .now) -> RecordingStatus {
        RecordingStatus(phase: .finishing, timerStart: now, step: step, progress: progress)
    }

    /// Done: "De opname is klaar", with its length.
    public static func done(duration: Double, now: Date = .now) -> RecordingStatus {
        RecordingStatus(phase: .done, timerStart: now, duration: duration)
    }

    /// The recorded time at `now` (recording or paused).
    public func elapsed(at now: Date = .now) -> TimeInterval {
        max(0, (pausedAt ?? now).timeIntervalSince(timerStart))
    }
}

/// What the Lock Screen's and the Dynamic Island's buttons ask the app to do.
public enum RecordingAction: String, Sendable {
    case pause, resume, stop
    /// Resume once the app has come to the front for it (after `resume` was refused in the
    /// background): a refusal now is shown in the app.
    case resumeInApp
}

/// The app sets this at launch; the intents call it in the app's process. Returns whether it worked.
@MainActor public enum RecordingControls {
    public static var handler: (@MainActor @Sendable (RecordingAction) async -> Bool)?

    /// Runs `action` through the handler: false when there is none (yet).
    public static func perform(_ action: RecordingAction) async -> Bool {
        guard let handler else { return false }
        return await handler(action)
    }
}

/// Where the app shows a recording's status outside the app. The app calls show for every state
/// change and end when it is over (status nil: remove at once).
@MainActor public protocol RecordingStatusDisplay: AnyObject {
    func show(_ status: RecordingStatus, for recording: UUID)
    func end(_ status: RecordingStatus?, for recording: UUID, dismissAfter: TimeInterval)
}

/// The link a tap on the Live Activity opens: notetaker://recording/<uuid>. The app registers the
/// scheme and opens the recording.
public enum RecordingLink {
    public static let scheme = "notetaker"

    public static func url(for recording: UUID) -> URL {
        URL(string: "\(scheme)://recording/\(recording.uuidString)")!
    }

    /// The recording a link opens, or nil when it is not such a link.
    public static func recording(in url: URL) -> UUID? {
        guard url.scheme?.lowercased() == scheme, url.host()?.lowercased() == "recording" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1 else { return nil }
        return UUID(uuidString: parts[0])
    }
}

/// Texts the activity shows that are not plain catalog strings.
enum RecordingText {
    /// "45 s", "52 min", "1 u 28 min" (as the app's own lists: whole minutes from a minute on).
    static func length(_ seconds: Double, locale: Locale = .autoupdatingCurrent) -> String {
        // Rounded first: 59.6 s is "1 min", not "60 s".
        let seconds = max(0, seconds.isFinite ? seconds : 0).rounded()
        if seconds < 60 {
            return Duration.seconds(seconds)
                .formatted(.units(allowed: [.seconds], width: .abbreviated).locale(locale))
        }
        let minutes = (seconds / 60).rounded() * 60
        return Duration.seconds(minutes).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated).locale(locale))
    }

    /// A progress of 0...1, clamped; nil stays nil.
    static func fraction(_ progress: Double?) -> Double? {
        progress.map { min(max($0.isFinite ? $0 : 0, 0), 1) }
    }
}
