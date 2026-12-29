import Foundation
import NoteTakerUI
import Testing

/// Runs inside the iOS app (hosted tests): the app bundle links SttKit and the Rust core correctly.
struct NoteTakerAppTests {
    @Test func selfTestPassesInsideTheApp() async throws {
        let result = try await SelfTest.run()
        #expect(result.passed)
    }

    @Test func bundleIdentifier() {
        #expect(Bundle.main.bundleIdentifier == "biz.simplon.notetaker")
    }

    @Test func recordsInTheBackground() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        #expect(modes == ["audio", "remote-notification"])
    }

    /// Without it the system refuses to run the finishing work in the background.
    @Test @MainActor func mayFinishInTheBackground() {
        let ids = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        #expect(ids == [ContinuedProcessing.prefix + ".*"])
    }

    /// A tap on the recording's Live Activity opens this link in the app.
    @Test func opensTheLiveActivitysLink() {
        let types = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
        let schemes = types?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        #expect(schemes == ["notetaker"]) // RecordingLink.scheme
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool == true)
    }

    /// A job submits its own BGContinuedProcessingTask (the simulator refuses it: then only the
    /// short background task carries it). Submitting one without a launch handler ends the app.
    @Test @MainActor func backgroundWorkDoesNotEndTheApp() async throws {
        let work = ContinuedProcessing()
        let job = work.begin(title: "Opname afronden", subtitle: "Laatste woorden uitschrijven…")
        var support: [BackgroundSupport] = []
        job.onSupport { support.append($0) }
        job.update(subtitle: "Sprekers herkennen…", progress: 0.5)
        try await Task.sleep(for: .seconds(1))
        // The simulator refuses the task: the page doesn't say that the person may leave.
        #if targetEnvironment(simulator)
        #expect(support == [.asked, .brief])
        #endif
        job.end(success: true)
        let second = work.begin(title: "Geluidsbestand uitschrijven", subtitle: "Wordt uitgeschreven")
        try await Task.sleep(for: .milliseconds(500))
        second.end(success: false)
    }

    /// A queue hands each job over to the next: waiting for the next one's task never hangs, and
    /// taking over from a finished job ends it (here the simulator refuses the tasks).
    @Test @MainActor func aQueueOfBackgroundWorkHandsOver() async throws {
        let work = ContinuedProcessing()
        let first = work.begin(title: "Geluidsbestand uitschrijven", subtitle: "Wordt uitgeschreven")
        let clock = ContinuousClock()
        let start = clock.now
        await first.started()
        let next = work.begin(title: "Geluidsbestand uitschrijven", subtitle: "Wordt uitgeschreven")
        await next.started()
        #expect(clock.now - start < .seconds(12))
        next.takeOver(from: first, success: true)
        // Ending the one taken over from again does nothing.
        first.end(success: true)
        next.end(success: true)
    }
}
