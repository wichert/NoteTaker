import Foundation
import Testing
@testable import RecordingActivity

/// The Live Activity's content state (ADR 0011): the factories set the timer so the system can run
/// it, and it stays far under ActivityKit's 4 KB.
struct RecordingStatusTests {
    let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test func recordingStartsTheTimerAtNowMinusTheElapsedTime() {
        let status = RecordingStatus.recording(elapsed: 724, now: now)
        #expect(status.phase == .recording)
        #expect(status.timerStart == now.addingTimeInterval(-724))
        #expect(status.pausedAt == nil)
        #expect(!status.pausedByCall)
        #expect(status.elapsed(at: now) == 724)
        #expect(status.elapsed(at: now.addingTimeInterval(10)) == 734)
    }

    @Test func pausedStopsTheTimerNow() {
        let status = RecordingStatus.paused(elapsed: 871, byCall: true, now: now)
        #expect(status.phase == .paused)
        #expect(status.timerStart == now.addingTimeInterval(-871))
        #expect(status.pausedAt == now)
        #expect(status.pausedByCall)
        // The time stands still while paused.
        #expect(status.elapsed(at: now.addingTimeInterval(300)) == 871)

        #expect(!RecordingStatus.paused(elapsed: 1, byCall: false, now: now).pausedByCall)
    }

    @Test func finishingAndDone() {
        let finishing = RecordingStatus.finishing(.speakers, progress: 0.4, now: now)
        #expect(finishing.phase == .finishing)
        #expect(finishing.step == .speakers)
        #expect(finishing.progress == 0.4)
        #expect(finishing.pausedAt == nil)
        #expect(RecordingStatus.finishing(.lastWords, progress: nil, now: now).progress == nil)

        let done = RecordingStatus.done(duration: 5280, now: now)
        #expect(done.phase == .done)
        #expect(done.duration == 5280)
        #expect(done.step == nil)
    }

    @Test func survivesACodableRoundTrip() throws {
        let statuses: [RecordingStatus] = [
            .recording(elapsed: 12, now: now),
            .paused(elapsed: 871, byCall: true, now: now),
            .finishing(.lastWords, progress: nil, now: now),
            .finishing(.speakers, progress: 0.4, now: now),
            .finishing(.waitsForApp, progress: nil, now: now),
            .done(duration: 5280, now: now),
        ]
        for status in statuses {
            let data = try JSONEncoder().encode(status)
            #expect(try JSONDecoder().decode(RecordingStatus.self, from: data) == status)
            // ActivityKit allows 4 KB for the attributes and the state together.
            #expect(data.count < 512)
        }
    }

    @Test func theLengthIsShortAndLocalized() {
        let nl = Locale(identifier: "nl_NL")
        #expect(RecordingText.length(45, locale: nl).contains("45"))
        #expect(RecordingText.length(52 * 60 + 10, locale: nl).contains("52"))
        let long = RecordingText.length(88 * 60 + 5, locale: nl)
        #expect(long.contains("1") && long.contains("28"))
        #expect(!long.contains("5 s"))
    }

    @Test func progressIsClamped() {
        #expect(RecordingText.fraction(nil) == nil)
        #expect(RecordingText.fraction(-1) == 0)
        #expect(RecordingText.fraction(0.4) == 0.4)
        #expect(RecordingText.fraction(3) == 1)
        #expect(RecordingText.fraction(.nan) == 0)
    }

    @Test func theLinkNamesTheRecording() throws {
        let id = UUID()
        let url = RecordingLink.url(for: id)
        #expect(url.absoluteString == "notetaker://recording/\(id.uuidString)")
        #expect(RecordingLink.recording(in: url) == id)
        #expect(RecordingLink.recording(in: try #require(URL(string: "notetaker://recording/\(id.uuidString.lowercased())"))) == id)
        #expect(RecordingLink.recording(in: try #require(URL(string: "notetaker://other/\(id.uuidString)"))) == nil)
        #expect(RecordingLink.recording(in: try #require(URL(string: "file:///tmp/a.m4a"))) == nil)
    }

    @MainActor @Test func theControlsGoThroughTheHandler() async {
        defer { RecordingControls.handler = nil }
        RecordingControls.handler = nil
        #expect(await RecordingControls.perform(.pause) == false)

        let seen = Seen()
        RecordingControls.handler = { action in
            seen.actions.append(action)
            return action != .resume
        }
        #expect(await RecordingControls.perform(.pause))
        #expect(await RecordingControls.perform(.resume) == false)
        #expect(seen.actions == [.pause, .resume])
    }

    @MainActor final class Seen {
        var actions: [RecordingAction] = []
    }
}
