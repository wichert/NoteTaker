#if os(iOS)
import ActivityKit
import Foundation
import os

/// The Live Activity of one recording. Only its id is fixed; everything shown is the status.
public struct RecordingActivityAttributes: ActivityAttributes {
    public typealias ContentState = RecordingStatus
    public let recordingID: UUID

    public init(recordingID: UUID) {
        self.recordingID = recordingID
    }
}

/// ActivityKit behind `RecordingStatusDisplay` (ADR 0011): requests the activity on the first show
/// (which iOS allows only in the foreground), updates it on every later one, and ends it with
/// `.after(now + dismissAfter)`, or `.immediate` without a status. When it is created it ends the
/// activities left over from an earlier run (`endLeftovers()`). With Live Activities turned off it
/// does nothing.
@MainActor public final class RecordingActivityController: RecordingStatusDisplay {
    private typealias RecordingActivity = Activity<RecordingActivityAttributes>
    private static let log = Logger(subsystem: "biz.simplon.notetaker", category: "RecordingActivity")

    /// The activity requested for each recording, by its id.
    private var requested: [UUID: RecordingActivity.ID] = [:]
    /// Updates and ends run one after the other, in the order the app asked for them.
    private var queue: Task<Void, Never>?

    public init() {
        if !RecordingActivity.activities.isEmpty {
            Task { await self.endLeftovers() }
        }
    }

    /// Ends, at once, the activities of an earlier run (a crash or a kill leaves them standing),
    /// and none this controller requested.
    public func endLeftovers() async {
        let mine = Set(requested.values)
        let ids = Set(RecordingActivity.activities.map(\.id)).subtracting(mine)
        guard !ids.isEmpty else { return }
        await enqueue { activities in
            for activity in activities where ids.contains(activity.id) {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }.value
    }

    public func show(_ status: RecordingStatus, for recording: UUID) {
        let content = ActivityContent(state: status, staleDate: nil)
        if let id = requested[recording], let activity = Self.activity(id), Self.isLive(activity) {
            enqueue { activities in
                await activities.first { $0.id == id }?.update(content)
            }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        // A new recording: every other recording's activity makes room, also one already ended
        // that still shows "De opname is klaar".
        requested = requested.filter { $0.key == recording }
        enqueue { activities in
            for activity in activities where activity.attributes.recordingID != recording {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        do {
            let activity = try RecordingActivity.request(
                attributes: RecordingActivityAttributes(recordingID: recording), content: content)
            requested[recording] = activity.id
        } catch {
            // In the background, or the system's limit: the recording goes on without it.
            Self.log.error("No Live Activity for the recording: \(error.localizedDescription, privacy: .public)")
            requested[recording] = nil
        }
    }

    public func end(_ status: RecordingStatus?, for recording: UUID, dismissAfter: TimeInterval) {
        guard let id = requested.removeValue(forKey: recording) else { return }
        let content = status.map { ActivityContent(state: $0, staleDate: nil) }
        let policy: ActivityUIDismissalPolicy = status == nil ? .immediate : .after(.now.addingTimeInterval(dismissAfter))
        enqueue { activities in
            await activities.first { $0.id == id }?.end(content, dismissalPolicy: policy)
        }
    }

    // MARK: - ActivityKit

    private static func activity(_ id: RecordingActivity.ID) -> RecordingActivity? {
        RecordingActivity.activities.first { $0.id == id }
    }

    private static func isLive(_ activity: RecordingActivity) -> Bool {
        switch activity.activityState {
        case .active, .stale, .pending: true
        case .ended, .dismissed: false
        @unknown default: false
        }
    }

    /// Runs `work` after everything asked for before it. It looks the activities up itself, off
    /// the main actor: an `Activity` is not Sendable, so none is handed over.
    @discardableResult
    private func enqueue(_ work: @escaping @Sendable ([RecordingActivity]) async -> Void) -> Task<Void, Never> {
        let previous = queue
        let task = Task.detached {
            await previous?.value
            await work(RecordingActivity.activities)
        }
        queue = task
        return task
    }
}
#endif
