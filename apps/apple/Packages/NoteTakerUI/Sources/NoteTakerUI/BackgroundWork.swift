import Foundation
#if os(iOS)
import BackgroundTasks
import os
import UIKit
#endif

/// Long work after a recording, or for an import, that may go on when the person leaves the app
/// (ADR 0011). On iOS the system shows its progress (``ContinuedProcessing``); the Mac needs none.
@MainActor public protocol BackgroundWork: AnyObject {
    /// Work starts: `title` and `subtitle` are what the system shows. Never a recording's title.
    func begin(title: String, subtitle: String) -> any BackgroundJob
    /// Keeps the app running a little while it moves from one job to the next, shown nowhere.
    func hold() -> any BackgroundJob
}

/// What keeps the app running for a ``BackgroundJob`` when the person leaves the app.
public enum BackgroundSupport: Sendable, Equatable {
    /// The system hasn't answered yet.
    case asked
    /// It lets the work go on for as long as it takes.
    case granted
    /// It refused: the work goes on for a short while (iOS: about 30 s).
    case brief
    /// That while is over, with the app in the background: the work stands still from now on,
    /// until the app is opened.
    case over
}

/// One piece of ``BackgroundWork``.
@MainActor public protocol BackgroundJob: AnyObject {
    /// How far it is, 0...1 (nil: not known).
    func update(subtitle: String, progress: Double?)
    func end(success: Bool)
    /// Calls `handler` at each change of what keeps the app running for this job; first `.asked`.
    func onSupport(_ handler: @escaping @MainActor (BackgroundSupport) -> Void)
    /// Returns once what keeps the app running for this job is in place (iOS: the system has
    /// started its task, or refused it), so the job before it may end.
    func started() async
    /// Ends `previous`, the job before this one, whose work is done. iOS: if the system refused
    /// this job a task of its own, it takes over the one `previous` still has.
    func takeOver(from previous: any BackgroundJob, success: Bool)
}

public extension BackgroundJob {
    func started() async {}
    func onSupport(_ handler: @escaping @MainActor (BackgroundSupport) -> Void) {}

    func takeOver(from previous: any BackgroundJob, success: Bool) {
        previous.end(success: success)
    }
}

#if os(iOS)
/// ``BackgroundWork`` as a `BGContinuedProcessingTask` per job: iOS shows its progress and lets it
/// go on in the background. Info.plist permits `<prefix>.*`; each request registers its own
/// identifier (`<prefix>.<uuid>`) just before it is submitted, as these tasks may (submitting one
/// that has no launch handler ends the app). Each job also holds a short background task from the
/// start, which carries it until the system task runs, and where that can't be had: in the
/// simulator, or a job begun with the app already in the background (Stop on the Lock Screen).
///
/// If the system ends the task early (or the person stops it), the work is not stopped: it
/// stands still while the app is suspended, and the job says so just before
/// (``BackgroundSupport/over``). When the app comes to the front again, the job asks for a new task. An app that is killed meanwhile finds the recording interrupted, or the import
/// "importing", on the next launch (ADR 0004).
@MainActor public final class ContinuedProcessing: BackgroundWork {
    /// The identifiers' prefix, as in `BGTaskSchedulerPermittedIdentifiers` (with `.*`).
    public nonisolated static let prefix = (Bundle.main.bundleIdentifier ?? "biz.simplon.notetaker") + ".finish"

    /// The jobs going on, by the identifier of their request.
    private var jobs: [String: Job] = [:]
    private var observers: [NSObjectProtocol] = []
    private nonisolated static let log = Logger(subsystem: "biz.simplon.notetaker", category: "background")

    public init() {
        observers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.cameBack() } },
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.left() } },
        ]
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    public func begin(title: String, subtitle: String) -> any BackgroundJob {
        let job = Job(title: title, subtitle: subtitle) { [weak self] job in self?.forget(job) }
        job.rehome = { [weak self] id, job in self?.jobs[id] = job }
        // To whichever job carries the task now.
        job.expired = { [weak self] id in self?.jobs[id]?.expire(id) }
        job.holdOn()
        submit(job)
        return job
    }

    public func hold() -> any BackgroundJob {
        let job = Job(title: "Notulist", subtitle: "") { _ in }
        job.holdOn()
        job.settle()
        return job
    }

    /// Asks the system for a task for `job`, under a new identifier.
    private func submit(_ job: Job) {
        let id = "\(Self.prefix).\(UUID().uuidString)"
        // Each identifier once (it is new); false if Info.plist doesn't permit it.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] task in
            MainActor.assumeIsolated { self?.launched(task) }
        }
        guard registered else {
            Self.log.error("BGContinuedProcessingTask not registered: \(id, privacy: .public) is not permitted")
            job.refused()
            return
        }
        jobs[id] = job
        job.requests.insert(id)
        job.waitingFor = id
        job.support = .asked
        // With `.fail` the system starts it at once or refuses it; never wait for longer. A launch
        // after that finds the job carried on, and is completed at once.
        Task {
            try? await Task.sleep(for: .seconds(5))
            if job.waitingFor == id { job.refused() }
            job.settle()
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: job.title, subtitle: job.subtitle)
        // Now or not at all: queued, it might only start once the work is done.
        request.strategy = .fail
        Task {
            do {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
            } catch {
                // In the simulator, or with the app not in front: the short task carries it.
                Self.log.info("BGContinuedProcessingTask not started: \(error.localizedDescription, privacy: .public)")
                if job.waitingFor == id { job.refused() }
                job.settle()
            }
        }
    }

    private func launched(_ task: BGTask) {
        guard let task = task as? BGContinuedProcessingTask, let job = jobs[task.identifier], !job.ended else {
            task.setTaskCompleted(success: true) // its work is done already
            return
        }
        job.attach(task)
    }

    /// The app is in front again: jobs whose task the system ended, or never ran, ask again.
    private func cameBack() {
        for job in distinctJobs {
            guard !job.ended, !job.running, !job.waiting else { continue }
            job.holdOn()
            submit(job)
        }
    }

    /// The person leaves the app: a job whose task ended while it was in front still gets the
    /// short time, and with that the moment to say that it stands still.
    private func left() {
        for job in distinctJobs where !job.ended { job.holdOn() }
    }

    private var distinctJobs: [Job] {
        Dictionary(grouping: jobs.values, by: ObjectIdentifier.init).compactMap(\.value.first)
    }

    private func forget(_ job: Job) {
        for id in job.requests {
            jobs[id] = nil
            // Not run yet: the system needn't show work that is done.
            if !job.ran(id) { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id) }
        }
    }

    final class Job: BackgroundJob {
        let title: String
        private(set) var subtitle: String
        /// Its requests' identifiers, and the one the system runs.
        var requests: Set<String> = []
        private var launched: Set<String> = []
        /// The request submitted that has not run or failed yet (at most 5 s).
        var waitingFor: String?
        var waiting: Bool { waitingFor != nil }
        private var bridge: UIBackgroundTaskIdentifier = .invalid
        private var task: BGContinuedProcessingTask?
        private var progress: Double?
        private(set) var ended = false
        private let done: (Job) -> Void
        /// The system's task `id` now carries this job.
        var rehome: ((String, Job) -> Void)?
        /// The system ended task `id`. Sendable: the system may call the expiration handler on
        /// any thread, and a main-actor closure would trap there.
        var expired: (@MainActor @Sendable (String) -> Void)?

        init(title: String, subtitle: String, done: @escaping (Job) -> Void) {
            self.title = title
            self.subtitle = subtitle
            self.done = done
        }

        var support = BackgroundSupport.asked {
            didSet { if support != oldValue, !ended { supportChanged?(support) } }
        }
        private var supportChanged: (@MainActor (BackgroundSupport) -> Void)?

        func onSupport(_ handler: @escaping @MainActor (BackgroundSupport) -> Void) {
            supportChanged = handler
            handler(support)
        }

        /// The system doesn't run a task for it.
        func refused() {
            waitingFor = nil
            if task == nil, support != .over { support = .brief }
            standStill()
            settle()
        }

        var running: Bool { task != nil }
        func ran(_ id: String) -> Bool { launched.contains(id) }

        /// Whether its first request has been started or refused.
        private var settled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func started() async {
            if settled { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func settle() {
            guard !settled else { return }
            settled = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }

        /// A short background task, until the system task runs (or for as long as it lasts).
        func holdOn() {
            guard bridge == .invalid else { return }
            bridge = UIApplication.shared.beginBackgroundTask(withName: title) { [weak self] in
                MainActor.assumeIsolated { self?.bridgeExpired() }
            }
            // iOS gives none: the app is suspended right away.
            if bridge == .invalid { standStill() }
        }

        /// The short time is almost over. The system waits a few seconds more; one is enough for
        /// what is shown outside the app to be passed on.
        private func bridgeExpired() {
            let expired = bridge
            bridge = .invalid
            guard expired != .invalid else { return }
            standStill()
            guard support == .over else {
                UIApplication.shared.endBackgroundTask(expired)
                return
            }
            Task {
                try? await Task.sleep(for: .seconds(1))
                UIApplication.shared.endBackgroundTask(expired)
            }
        }

        /// Nothing keeps the app running for this job any more, unless it is in front.
        private func standStill() {
            guard !ended, task == nil, bridge == .invalid else { return }
            if UIApplication.shared.applicationState == .background { support = .over }
        }

        func attach(_ task: BGContinuedProcessingTask) {
            launched.insert(task.identifier)
            requests.insert(task.identifier)
            if let current = self.task, current !== task {
                // Its own request ran late, after it took over another task: one is enough.
                task.setTaskCompleted(success: true)
                return
            }
            waitingFor = nil
            self.task = task
            support = .granted
            settle()
            // A task carried over from the job before starts again for this one, with its title.
            task.progress.totalUnitCount = 1_000
            task.progress.completedUnitCount = 0
            if task.title != title || task.subtitle != subtitle { task.updateTitle(title, subtitle: subtitle) }
            let id = task.identifier
            let expired = expired
            task.expirationHandler = { @Sendable in
                // The work goes on while it can; the system's task ends now.
                DispatchQueue.main.async { MainActor.assumeIsolated { expired?(id) } }
            }
            show()
        }

        func takeOver(from previous: any BackgroundJob, success: Bool) {
            // Only when its own request was refused (not one that may still run).
            if task == nil, !waiting, !ended, let previous = previous as? Job, let carried = previous.giveUpTask() {
                rehome?(carried.identifier, self)
                attach(carried)
            }
            previous.end(success: success)
        }

        /// Its task, for the next job to carry on (it ends without completing it).
        private func giveUpTask() -> BGContinuedProcessingTask? {
            guard let task, !ended else { return nil }
            self.task = nil
            requests.remove(task.identifier)
            return task
        }

        func update(subtitle: String, progress: Double?) {
            self.subtitle = subtitle
            if let progress { self.progress = max(self.progress ?? 0, progress) }
            show()
        }

        func end(success: Bool) {
            guard !ended else { return }
            ended = true
            if let task {
                if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
                task.setTaskCompleted(success: success)
            }
            task = nil
            endBridge()
            settle()
            done(self)
        }

        private func endBridge() {
            guard bridge != .invalid else { return }
            UIApplication.shared.endBackgroundTask(bridge)
            bridge = .invalid
        }

        private func show() {
            guard let task else { return }
            if subtitle != task.subtitle || title != task.title { task.updateTitle(title, subtitle: subtitle) }
            // Only forwards, as the work goes.
            let units = Int64(min(1, max(0, progress ?? 0)) * 1_000)
            task.progress.completedUnitCount = max(task.progress.completedUnitCount, units)
        }

        /// The system ended task `id`: if this job still carries it, it lets it go.
        func expire(_ id: String) {
            guard let task, task.identifier == id else { return }
            self.task = nil
            support = .brief
            standStill()
            guard support == .over else {
                task.setTaskCompleted(success: false)
                return
            }
            // As when the short time is over.
            Task {
                try? await Task.sleep(for: .seconds(1))
                task.setTaskCompleted(success: false)
            }
        }
    }
}
#endif
