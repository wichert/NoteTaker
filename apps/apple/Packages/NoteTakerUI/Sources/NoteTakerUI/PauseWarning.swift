import Foundation
#if os(iOS)
import os
import UserNotifications
#endif

/// Tells the person that a recording stays paused after a call or another interruption, or that
/// finishing it stands still (ADR 0011): with the phone locked on the table, nothing else would.
/// Never a recording's title.
@MainActor public protocol PauseWarning: AnyObject {
    /// A recording has started: asks for permission, the first time.
    func prepare()
    /// The interruption is over, but the recording doesn't go on.
    func warn(byCall: Bool, for recording: UUID)
    /// Finishing it stands still until the app is opened.
    func warnUnfinished(for recording: UUID)
    /// It goes on, or is over: takes the warning back, also one not shown yet.
    func clear(for recording: UUID)
}

#if os(iOS)
/// A notification with a sound. Not shown while the app is in front: the record screen says it.
public final class PauseNotification: PauseWarning {
    /// Longer than ``AppModel/resumeRetries`` take, so one that succeeds takes it back in time.
    /// The system keeps the time: it comes also when the app is suspended meanwhile.
    private static let delay: TimeInterval = 5
    private nonisolated static let log = Logger(subsystem: "biz.simplon.notetaker", category: "recording")
    private var warned: Set<UUID> = []

    public init() {}

    public func prepare() {
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    public func warn(byCall: Bool, for recording: UUID) {
        notify(
            String(localized: "De opname is gepauzeerd", bundle: .module),
            byCall
                ? String(localized: "Er kwam een gesprek tussen. Open Notulist om verder op te nemen.", bundle: .module)
                : String(localized: "De microfoon was even niet beschikbaar. Open Notulist om verder op te nemen.", bundle: .module),
            for: recording)
    }

    /// Planned ahead too: work that is just done in the last seconds takes it back.
    public func warnUnfinished(for recording: UUID) {
        notify(
            String(localized: "De opname is nog niet klaar", bundle: .module),
            String(localized: "Open Notulist om af te ronden.", bundle: .module), for: recording)
    }

    private func notify(_ title: String, _ body: String, for recording: UUID) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: Self.delay, repeats: false)
        warned.insert(recording)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.identifier(recording), content: content, trigger: trigger)
        ) { error in
            if let error { Self.log.error("No warning: \(error.localizedDescription, privacy: .public)") }
        }
    }

    public func clear(for recording: UUID) {
        guard warned.remove(recording) != nil else { return }
        let ids = [Self.identifier(recording)]
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
    }

    private static func identifier(_ recording: UUID) -> String { "paused.\(recording.uuidString)" }
}
#endif
