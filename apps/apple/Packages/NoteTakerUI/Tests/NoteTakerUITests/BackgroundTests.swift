import AVFoundation
import Foundation
import os
import SttKit
import Testing
@testable import NoteTakerUI
import RecordingActivity

/// Recording on an iPhone (ADR 0011): the system taking the microphone, and work that goes on in
/// the background. With fakes, so they run on the Mac too.
@MainActor
struct BackgroundTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIBg-\(UUID().uuidString)")
    static let speech = syntheticAudio(seconds: 30, seed: 3)
    var speech: [Float] { Self.speech }

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    /// A recording at 5× real time, and the system's interruptions to send it. Its sound never ends:
    /// on a busy machine a call comes late, and after it there has to be sound to go on with.
    func recording() async throws -> (AppModel, AsyncStream<AudioInterruption>.Continuation) {
        let (stream, system) = AsyncStream<AudioInterruption>.makeStream()
        let input = AudioInput.fake(speech, speed: 5, repeats: true, interruptions: { stream })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        await model.start()
        await model.startRecording()
        try await waitUntil { (model.active?.status.duration ?? 0) >= 2 }
        return (model, system)
    }

    /// Waits until all sound captured before the pause is in the recording, and returns its
    /// duration. On a slow simulator the processing lags far behind the capture and comes in
    /// bursts, so that it stands still for a while says nothing.
    func standsStill(_ model: AppModel) async throws -> Double {
        let capture = try #require(model.capture as? FakeAudioCapture)
        try await waitUntil { model.active?.status.duration == Double(capture.delivered) / 16_000 }
        // It can be up to date with a microphone that goes on, too.
        let delivered = capture.delivered
        try await Task.sleep(for: .milliseconds(300))
        #expect(capture.delivered == delivered, "the microphone should be paused")
        return Double(delivered) / 16_000
    }

    @Test func aCallPausesAndTheRecordingGoesOnAfterIt() async throws {
        let (model, system) = try await recording()
        system.yield(.began(.call))
        try await waitUntil { model.active?.pause == .call }
        let paused = try await standsStill(model)
        system.yield(.ended(shouldResume: true))
        try await waitUntil { model.active?.pause == nil }
        try await waitUntil { (model.active?.status.duration ?? 0) > paused + 1 }
        await model.stopRecording()
        #expect(model.recordings.first?.state == .ready)
    }

    @Test func withoutTheSystemsAdviceItWaitsForThePerson() async throws {
        let (model, system) = try await recording()
        system.yield(.began(.otherApp))
        try await waitUntil { model.active?.pause == .otherApp }
        let paused = try await standsStill(model)
        system.yield(.ended(shouldResume: false))
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.active?.pause == .otherApp)
        #expect(try await standsStill(model) == paused)
        // "Verder opnemen".
        model.resumeRecording()
        #expect(model.active?.pause == nil)
        try await waitUntil { (model.active?.status.duration ?? 0) > paused + 1 }
        await model.stopRecording()
    }

    /// A recording whose microphone iOS refuses after an interruption while `refused` is true
    /// (a rejected call with the phone locked), and the warnings given.
    func refusedRecording(
        retries: [Duration]
    ) async throws -> (AppModel, AsyncStream<AudioInterruption>.Continuation, OSAllocatedUnfairLock<Bool>, FakePauseWarning) {
        let (stream, system) = AsyncStream<AudioInterruption>.makeStream()
        let refused = OSAllocatedUnfairLock(initialState: true)
        let input = AudioInput.fake(
            speech, speed: 5, repeats: true, interruptions: { stream }, refusesResume: { refused.withLock { $0 } })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        let warning = FakePauseWarning()
        model.pauseWarning = warning
        model.resumeRetries = retries
        await model.start()
        await model.startRecording()
        try await waitUntil { (model.active?.status.duration ?? 0) >= 2 }
        #expect(warning.prepared == 1)
        system.yield(.began(.call))
        try await waitUntil { model.active?.pause == .call }
        #expect(warning.shown.isEmpty)
        return (model, system, refused, warning)
    }

    @Test func aRefusedResumeIsTriedAgain() async throws {
        let (model, system, refused, warning) = try await refusedRecording(
            retries: Array(repeating: .milliseconds(100), count: 10_000))
        let paused = try await standsStill(model)
        system.yield(.ended(shouldResume: true))
        try await waitUntil { warning.shown.count == 1 }
        #expect(warning.byCall == [true])
        #expect(model.active?.pause == .call)
        // The microphone comes free: it goes on by itself, and the warning is taken back.
        refused.withLock { $0 = false }
        try await waitUntil { model.active?.pause == nil }
        #expect(warning.shown.isEmpty)
        try await waitUntil { (model.active?.status.duration ?? 0) > paused + 1 }
        #expect(model.recordingError == nil)
        await model.stopRecording()
    }

    @Test func aRecordingThatStaysPausedGoesOnWhenTheAppOpens() async throws {
        let (model, system, refused, warning) = try await refusedRecording(retries: [.milliseconds(10)])
        // During the call the app comes to the front: not yet.
        refused.withLock { $0 = false }
        model.resumeAfterInterruption()
        #expect(model.active?.pause == .call)
        refused.withLock { $0 = true }
        system.yield(.ended(shouldResume: true))
        try await waitUntil { warning.shown.count == 1 }
        await model.resumeRetry?.value // past the last new try
        refused.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.active?.pause == .call)
        #expect(warning.shown.count == 1)
        model.resumeAfterInterruption()
        #expect(model.active?.pause == nil)
        #expect(warning.shown.isEmpty)
        // Paused by the person since: opening the app doesn't undo that.
        model.pauseRecording()
        model.resumeAfterInterruption()
        #expect(model.active?.pause == .person)
        await model.stopRecording()
    }

    @Test func withoutTheSystemsAdviceThePersonIsWarned() async throws {
        let (model, system, refused, warning) = try await refusedRecording(retries: [.milliseconds(10)])
        refused.withLock { $0 = false }
        system.yield(.ended(shouldResume: false))
        try await waitUntil { warning.shown.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.active?.pause == .call) // not tried by itself
        // A next call takes the warning back; after it, there is one again.
        system.yield(.began(.call))
        try await waitUntil { warning.shown.isEmpty }
        system.yield(.ended(shouldResume: false))
        try await waitUntil { warning.shown.count == 1 }
        await model.stopRecording()
        #expect(warning.shown.isEmpty)
    }

    @Test func aPauseOfThePersonsOwnStaysTheirs() async throws {
        let (model, system) = try await recording()
        model.pauseRecording()
        #expect(model.active?.pause == .person)
        // A call during the pause neither changes why it is paused nor resumes after.
        let paused = try await standsStill(model)
        system.yield(.began(.call))
        system.yield(.ended(shouldResume: true))
        try await Task.sleep(for: .milliseconds(500))
        #expect(model.active?.pause == .person)
        #expect(try await standsStill(model) == paused)
        // The interruptions were read, not missed: once going on, a call pauses it.
        model.resumeRecording()
        system.yield(.began(.call))
        try await waitUntil { model.active?.pause == .call }
        await model.stopRecording()
    }

    @Test func aCallLearntOfLateSaysWhyItPaused() async throws {
        let (model, system) = try await recording()
        system.yield(.began(.otherApp))
        try await waitUntil { model.active?.pause == .otherApp }
        // CallKit tells of the ringing call a moment after the microphone was taken.
        system.yield(.began(.call))
        try await waitUntil { model.active?.pause == .call }
        // Nothing says better than a call.
        system.yield(.began(.otherApp))
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.active?.pause == .call)
        system.yield(.ended(shouldResume: true))
        try await waitUntil { model.active?.pause == nil }
        await model.stopRecording()
    }

    @Test func aMicrophoneGoneByNoAppIsNotBlamedOnOne() async throws {
        let (model, system) = try await recording()
        system.yield(.began(.unavailable))
        try await waitUntil { model.active?.pause == .unavailable }
        #expect(model.active?.pause?.byTheSystem == true)
        system.yield(.ended(shouldResume: true))
        try await waitUntil { model.active?.pause == nil }
        await model.stopRecording()
    }

    @Test func aFailedFinishEndsEverything() async throws {
        let (model, _) = try await recording()
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        let display = FakeStatusDisplay()
        model.statusDisplay = display
        let id = try #require(model.active?.id)
        // The transcript can't be saved (a failing disk): the final pass throws.
        let folder = model.store.folder(for: id)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await model.stopRecording()
        #expect(model.active == nil)
        #expect(model.recordingError != nil)
        #expect(work.jobs.first?.ended == true)
        #expect(work.jobs.first?.success == false)
        #expect(display.ended.count == 1)
        #expect(display.ended.first?.status == nil)
    }

    /// Stopped, and telling the speakers apart until the gate opens.
    func finishing() async throws -> (AppModel, FakeBackgroundWork.Job, FakePauseWarning, FakeStatusDisplay, SlowSpeakerEngine, Task<Void, Never>) {
        let engine = SlowSpeakerEngine()
        let models = ModelProvider(isDownloaded: { true }, load: { _ in
            Engines(asr: FakeAsrEngine(), vad: FakeVoiceActivityDetector(), speakers: engine)
        })
        let model = AppModel(
            store: RecordingStore(baseDirectory: base), models: models, input: .fake(speech, speed: 5))
        let work = FakeBackgroundWork(), warning = FakePauseWarning(), display = FakeStatusDisplay()
        model.backgroundWork = work
        model.pauseWarning = warning
        model.statusDisplay = display
        await model.start()
        await model.startRecording()
        try await waitUntil { (model.active?.status.duration ?? 0) >= 2 }
        let stop = Task { await model.stopRecording() }
        try await waitUntil { display.shown.last?.step == .speakers && display.shown.last?.progress == 0.5 }
        return (model, try #require(work.jobs.first), warning, display, engine, stop)
    }

    @Test func finishingThatStandsStillAsksToOpenTheApp() async throws {
        let (model, job, warning, display, engine, stop) = try await finishing()
        let id = try #require(model.active?.id)
        #expect(model.active?.finishingSupport == .asked)
        // Refused (Stop on the Lock Screen): it goes on for a short while, so nothing to say yet.
        job.support?(.brief)
        #expect(model.active?.finishingSupport == .brief)
        #expect(warning.unfinished.isEmpty)
        #expect(display.shown.last?.step == .speakers)
        // The time is over: no bar that stands still, but what to do.
        job.support?(.over)
        #expect(warning.unfinished == [id])
        #expect(display.shown.last?.phase == .finishing)
        #expect(display.shown.last?.step == .waitsForApp)
        #expect(display.shown.last?.progress == nil)
        // The app is opened: the progress is back, the notification gone.
        job.support?(.asked)
        #expect(warning.unfinished.isEmpty)
        #expect(display.shown.last?.step == .speakers)
        #expect(display.shown.last?.progress == 0.5)
        job.support?(.granted)
        #expect(model.active?.finishingSupport == .granted)
        engine.open()
        await stop.value
        #expect(model.recording(id)?.state == .ready)
        #expect(display.ended.last?.status?.phase == .done)
    }

    @Test func aRecordingDoneInTheLastSecondsTakesTheWarningBack() async throws {
        let (model, job, warning, display, engine, stop) = try await finishing()
        let id = try #require(model.active?.id)
        job.support?(.over)
        #expect(warning.unfinished == [id])
        engine.open()
        await stop.value
        #expect(model.recording(id)?.state == .ready)
        #expect(warning.unfinished.isEmpty)
        #expect(display.ended.last?.status?.phase == .done)
        // Too late to say anything: it is over.
        job.support?(.over)
        #expect(warning.unfinished.isEmpty)
    }

    /// A smoke test: syncing doesn't disturb the recording. (That the audio is synced before the
    /// journal is in `LiveRecording.sync`; a file's size can't show it.)
    @Test func syncingWhileRecordingKeepsWhatWasRecorded() async throws {
        let (model, _) = try await recording()
        await model.syncRecording()
        let id = try #require(model.active?.id)
        let audio = RecordingStore(baseDirectory: base).analysisURL(for: id)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? Int)
        #expect(size > 16_000 * 4) // more than a second of 16 kHz floats
        await model.stopRecording()
        #expect(model.recordings.first?.state == .ready)
    }

    @Test func finishingARecordingIsBackgroundWork() async throws {
        let (model, _) = try await recording()
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        await model.stopRecording()
        #expect(work.jobs.count == 1)
        #expect(work.jobs.first?.title.isEmpty == false)
        #expect(work.jobs.first?.ended == true)
        #expect(work.jobs.first?.success == true)
        // Progress all the way, the last words first, then the speakers: never seems stalled.
        let progress = work.jobs.first?.progress ?? []
        #expect(!progress.isEmpty)
        #expect(progress.allSatisfy { (0...1).contains($0) })
        #expect(progress.contains { $0 > AppModel.lastWordsShare })
    }

    @Test func anImportIsBackgroundWorkWithProgress() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        await model.start()
        let url = try wav(seconds: 8)
        let id = try #require(await model.importFiles([url]).first)
        try await waitUntil { model.recording(id)?.state == .ready && model.queue.isEmpty }
        try await waitUntil { work.jobs.first?.ended == true }
        let job = try #require(work.jobs.first)
        #expect(work.jobs.count == 1)
        #expect(!job.title.isEmpty)
        #expect(job.success == true)
        #expect(!job.progress.isEmpty)
        #expect(job.progress == job.progress.sorted())
    }

    @Test func aQueueOfImportsIsHeldAllTheWay() async throws {
        // The first waits for the engines until all three are in the queue: an import that is done
        // before the next file is copied has nothing to hand over to.
        let gate = Gate()
        let models = ModelProvider(isDownloaded: { true }, load: { _ in await gate.wait(); return .fake })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: models)
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        await model.start()
        let urls = try (1...3).map { try wav(seconds: 4, name: "Bestand \($0).wav") }
        let ids = await model.importFiles(urls)
        #expect(ids.count == 3)
        gate.open()
        try await waitUntil { ids.allSatisfy { model.recording($0)?.state == .ready } && model.queue.isEmpty }
        try await waitUntil { work.jobs.count == 3 && work.jobs.allSatisfy { $0.ended } }
        // Each job ended only after the next one's task had started: never a moment without one.
        for n in 0..<2 {
            let end = try #require(work.events.firstIndex(of: "end \(n)"))
            let next = try #require(work.events.firstIndex(of: "start \(n + 1)"))
            #expect(next < end, "\(work.events)")
        }
        #expect(work.jobs.allSatisfy { $0.success == true })
        #expect(work.holds.count >= 1)
        // The hold goes on while the queue does (the suggestion search after the imports, on a Mac).
        try await waitUntil { work.holds.allSatisfy { $0.ended } }
    }

    @Test func comingBackShowsTheStatusAgain() async throws {
        let (stream, _) = AsyncStream<AudioInterruption>.makeStream()
        let input = AudioInput.fake(speech, speed: 5, interruptions: { stream })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        let display = FakeStatusDisplay()
        model.statusDisplay = display
        await model.start()
        // Nothing recorded: nothing to show.
        model.refreshRecordingStatus()
        #expect(display.shown.isEmpty)
        await model.startRecording()
        try await waitUntil { !display.shown.isEmpty }
        let before = display.shown.count
        // The same status again (a Live Activity that couldn't be made in the background can be now).
        model.refreshRecordingStatus()
        #expect(display.shown.count == before + 1)
        #expect(display.shown.last?.phase == .recording)
        await model.stopRecording()
    }

    @Test func aContinuedRecordingNeverCountsFromZero() async throws {
        // Left behind by a crash: 20 s on disk.
        let store = RecordingStore(baseDirectory: base)
        let left = try await store.addRecording(title: "Onderbroken")
        try AppendableAudioFile(url: store.analysisURL(for: left.id)).append(Array(speech[..<(20 * 16_000)]))
        let (stream, system) = AsyncStream<AudioInterruption>.makeStream()
        let input = AudioInput.fake(speech, speed: 5, interruptions: { stream })
        let model = AppModel(store: store, models: .fake, input: input)
        let display = FakeStatusDisplay()
        model.statusDisplay = display
        await model.start()
        // A call takes the microphone the moment it starts, before the first status.
        system.yield(.began(.call))
        await model.continueRecording(left.id)
        try await waitUntil { display.shown.contains { $0.phase == .paused } }
        // Shown only once the time recorded before is known: never from 0:00.
        #expect(display.shown.allSatisfy { $0.elapsed() >= 19.5 }, "\(display.shown.map { $0.elapsed() })")
        #expect(display.shown.last { $0.phase == .paused }?.pausedByCall == true)
        await model.stopRecording()
    }

    @Test func theLockScreenFollowsTheRecording() async throws {
        let (stream, system) = AsyncStream<AudioInterruption>.makeStream()
        let input = AudioInput.fake(speech, speed: 5, interruptions: { stream })
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        let display = FakeStatusDisplay()
        model.statusDisplay = display
        await model.start()
        let id = try #require(await model.startRecording())
        try await waitUntil { display.phases == [.recording] }
        try await waitUntil { (model.active?.status.duration ?? 0) >= 2 }

        model.pauseRecording()
        let paused = try #require(display.shown.last)
        #expect(paused.phase == .paused && !paused.pausedByCall)
        #expect(abs(paused.elapsed() - (model.active?.status.duration ?? 0)) < 0.5)
        model.resumeRecording()
        system.yield(.began(.call))
        try await waitUntil { display.shown.last?.pausedByCall == true }
        system.yield(.ended(shouldResume: true))
        try await waitUntil { display.shown.last?.phase == .recording }
        // Only changes: the time is a timer, not updated every second.
        try await Task.sleep(for: .milliseconds(500))
        #expect(display.phases == [.recording, .paused, .recording, .paused, .recording])

        await model.stopRecording()
        #expect(display.shown.last?.phase == .finishing)
        #expect(display.ids == [id])
        let end = try #require(display.ended.first)
        #expect(display.ended.count == 1)
        #expect(end.id == id && end.status?.phase == .done)
        #expect(end.after == AppModel.doneShownFor)
        let duration = try #require(model.recording(id)?.duration)
        #expect(end.status?.duration == duration)
    }

    @Test func theLockScreensButtonsWork() async throws {
        let (model, _) = try await recording()
        #expect(await model.perform(.pause))
        #expect(model.active?.pause == .person)
        #expect(await model.perform(.resume))
        #expect(model.active?.pause == nil)
        // A card that was behind: it goes on already, so the intent needn't open the app.
        #expect(await model.perform(.resume))
        #expect(await model.perform(.resumeInApp))
        #expect(await model.perform(.stop))
        try await waitUntil { model.active == nil }
        #expect(model.recordings.first?.state == .ready)
        #expect(await model.perform(.pause) == false) // nothing being recorded
    }

    @Test func aTapOnTheLockScreenShowsTheRecording() async throws {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await model.start()
        let id = try #require(await model.importFiles([try wav(seconds: 2)]).first)
        model.selection = nil
        await model.open([RecordingLink.url(for: id)])
        #expect(model.selection == id)
        #expect(model.recordings.count == 1) // not imported as a file
        await model.open([RecordingLink.url(for: UUID())])
        #expect(model.selection == id) // a recording that is gone: nothing changes
        try await waitUntil { model.queue.isEmpty }

        // Tapped while the app starts: shown once the library is read.
        let next = AppModel(store: RecordingStore(baseDirectory: base), models: .fake)
        await next.open([RecordingLink.url(for: id)])
        #expect(next.selection == nil)
        await next.start()
        #expect(next.selection == id)
    }

    /// `seconds` of tone and silence, alternating per second, as a 48 kHz WAV.
    func wav(seconds: Int, name: String = "Bestand.wav") throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(name)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let n = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for i in 0..<Int(n) {
            buffer.floatChannelData![0][i] = (i / 48_000) % 2 == 1 ? 0.3 * sin(Float(i) * 0.06) : 0
        }
        try file.write(from: buffer)
        return url
    }
}

/// Halfway telling the speakers apart, it waits until it is let through.
final class SlowSpeakerEngine: SpeakerEngine {
    private let opened = OSAllocatedUnfairLock(initialState: false)

    func open() { opened.withLock { $0 = true } }

    func embed(_ source: any AudioSource, ranges: [Range<Int>]) async throws -> [[Float]] {
        try await FakeSpeakerEngine().embed(source, ranges: ranges)
    }

    func diarize(
        _ source: any AudioSource, upTo end: Int, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [SpeakerTurn] {
        progress(0.5)
        // However long that takes: with a limit, a slow machine could be past it before the test looks.
        while !opened.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(50)) }
        return try await FakeSpeakerEngine().diarize(source, upTo: end, progress: progress)
    }
}

@MainActor
final class FakeBackgroundWork: BackgroundWork {
    final class Job: BackgroundJob {
        let title: String
        let number: Int
        weak var work: FakeBackgroundWork?
        var progress: [Double] = []
        var ended = false
        var success: Bool?

        init(title: String, number: Int, work: FakeBackgroundWork?) {
            self.title = title
            self.number = number
            self.work = work
        }

        func update(subtitle: String, progress: Double?) {
            if let progress { self.progress.append(progress) }
        }

        /// What the system says keeps the app running for it.
        private(set) var support: (@MainActor (BackgroundSupport) -> Void)?

        func onSupport(_ handler: @escaping @MainActor (BackgroundSupport) -> Void) {
            support = handler
            handler(.asked)
        }

        func end(success: Bool) {
            #expect(!ended, "a job ends once")
            ended = true
            self.success = success
            work?.events.append("end \(number)")
        }

        /// As the system's task: it starts a moment after it was asked for.
        func started() async {
            try? await Task.sleep(for: .milliseconds(30))
            work?.events.append("start \(number)")
        }
    }

    var jobs: [Job] = []
    var holds: [Job] = []
    /// "start N" and "end N", in order.
    var events: [String] = []

    func hold() -> any BackgroundJob {
        let job = Job(title: "", number: -1, work: nil)
        holds.append(job)
        return job
    }

    func begin(title: String, subtitle: String) -> any BackgroundJob {
        let job = Job(title: title, number: jobs.count, work: self)
        jobs.append(job)
        return job
    }
}

/// The warnings now shown (or on their way).
@MainActor
final class FakePauseWarning: PauseWarning {
    var prepared = 0
    var shown: Set<UUID> = []
    var byCall: [Bool] = []
    /// Recordings whose finishing stands still, while the warning is shown.
    var unfinished: Set<UUID> = []

    func prepare() { prepared += 1 }

    func warn(byCall: Bool, for recording: UUID) {
        shown.insert(recording)
        self.byCall.append(byCall)
    }

    func warnUnfinished(for recording: UUID) { unfinished.insert(recording) }

    func clear(for recording: UUID) {
        shown.remove(recording)
        unfinished.remove(recording)
    }
}

@MainActor
final class FakeStatusDisplay: RecordingStatusDisplay {
    var shown: [RecordingStatus] = []
    var ids: Set<UUID> = []
    var ended: [(id: UUID, status: RecordingStatus?, after: TimeInterval)] = []
    var phases: [RecordingStatus.Phase] { shown.map(\.phase).filter { $0 != .finishing } }

    func show(_ status: RecordingStatus, for recording: UUID) {
        shown.append(status)
        ids.insert(recording)
    }

    func end(_ status: RecordingStatus?, for recording: UUID, dismissAfter: TimeInterval) {
        ended.append((recording, status, dismissAfter))
    }
}
