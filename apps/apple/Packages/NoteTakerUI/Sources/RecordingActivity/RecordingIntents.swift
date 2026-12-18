#if os(iOS)
import AppIntents
import Foundation

// The Live Activity's buttons (ADR 0011). They run in the app's own process, where the recording
// is (`allowedExecutionTargets = .main`), and call `RecordingControls.handler`, as the record
// screen's buttons do. They work without unlocking: Stop only ends the recording, it never
// removes anything. Not in Shortcuts or Spotlight: they mean something only during a recording.

/// "Pauze" on the Lock Screen and in the Dynamic Island.
public struct PauseRecordingIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Opname pauzeren"
    public static let isDiscoverable = false
    public static let supportedModes: IntentModes = .background
    public static var allowedExecutionTargets: IntentExecutionTargets { .main }

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await RecordingControls.perform(.pause)
        return .result()
    }
}

/// "Stoppen": ends the recording; the final pass follows, as after Stop in the app.
public struct StopRecordingIntent: LiveActivityIntent {
    public static let title: LocalizedStringResource = "Opname stoppen"
    public static let isDiscoverable = false
    public static let supportedModes: IntentModes = .background
    public static var allowedExecutionTargets: IntentExecutionTargets { .main }

    public init() {}

    public func perform() async throws -> some IntentResult {
        _ = await RecordingControls.perform(.stop)
        return .result()
    }
}

/// "Verder opnemen" after a pause. It starts the microphone again, so it is an
/// `AudioRecordingIntent` too (the recording keeps its Live Activity throughout). After an
/// interruption iOS may refuse the microphone to an app in the background: then the app comes to
/// the foreground (after unlocking) and resumes there.
public struct ResumeRecordingIntent: LiveActivityIntent, AudioRecordingIntent {
    public static let title: LocalizedStringResource = "Verder opnemen"
    public static let isDiscoverable = false
    public static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    public static var allowedExecutionTargets: IntentExecutionTargets { .main }

    public init() {}

    public func perform() async throws -> some IntentResult {
        if await RecordingControls.perform(.resume) {
            return .result()
        }
        try await continueInForeground(alwaysConfirm: false)
        _ = await RecordingControls.perform(.resumeInApp)
        return .result()
    }
}

/// The intents of this package. The app and the widget extension link it statically, and Xcode
/// then adds its App Intents metadata to theirs by itself (listing it in their own
/// `AppIntentsPackage` gives a warning); this is for a target that would link it dynamically.
public struct RecordingActivityIntents: AppIntentsPackage {}
#endif
