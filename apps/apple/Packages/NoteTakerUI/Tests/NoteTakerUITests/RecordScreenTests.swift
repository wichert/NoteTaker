import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// What the record screen and the page after Stop go by (mockups-ios 2a–2d, ADR 0011): a Stop
/// while it starts, the selection at Stop, the final pass's progress, an interrupted recording's
/// length, and no suggestions where they aren't shown.
@MainActor
struct RecordScreenTests {
    let fix = FixTests()
    let speech = syntheticAudio(seconds: 10, seed: 3)

    /// Holds the speech recognition's loading until it is let go.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            await withCheckedContinuation { c in
                let now = lock.withLock {
                    if open { return true }
                    waiting.append(c)
                    return false
                }
                if now { c.resume() }
            }
        }

        func letGo() {
            let held = lock.withLock {
                open = true
                defer { waiting = [] }
                return waiting
            }
            for c in held { c.resume() }
        }
    }

    /// Counts the microphones started.
    final class Captures: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        var count: Int { lock.withLock { made } }
        func add() { lock.withLock { made += 1 } }
    }

    /// Whether something awaited is over.
    @MainActor final class Done {
        var on = false
    }

    struct LoadFailed: Error {}

    func counting(_ captures: Captures) -> AudioInput {
        let speech = speech
        return AudioInput(
            permission: { .granted }, requestPermission: { true },
            makeCapture: {
                captures.add()
                return FakeAudioCapture(samples: speech, speed: 20)
            })
    }

    func model(_ gate: Gate? = nil, input: AudioInput? = nil, loads: Bool = true) async -> AppModel {
        let models = ModelProvider(isDownloaded: { true }, load: { _ in
            await gate?.wait()
            guard loads else { throw LoadFailed() }
            return .fake
        })
        let model = AppModel(
            store: RecordingStore(baseDirectory: fix.base), models: models, input: input ?? .fake(speech, speed: 20))
        await model.start()
        return model
    }

    @Test func aStopWhileItStartsStartsNoMicrophone() async throws {
        let gate = Gate()
        let captures = Captures()
        let model = await model(gate, input: counting(captures))
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        let starting = Task { await model.startRecording() }
        try await fix.waitUntil { model.active != nil }
        let id = try #require(model.active?.id)
        // Getting ready ("Spraakherkenning wordt voorbereid…"): Pauze waits for it.
        #expect(model.active?.isStarting == true)
        model.pauseRecording()
        #expect(model.active?.isPaused == false)

        // Not a dead end: the Stop is taken now. The page after it says the person can leave,
        // so the app is kept running from the Stop on, not from when the start is done.
        let stopping = Task { await model.stopRecording() }
        try await fix.waitUntil { model.active?.isStopping == true }
        #expect(work.jobs.count == 1)
        #expect(work.jobs.first?.ended == false)
        gate.letGo()
        #expect(await starting.value == nil)
        await stopping.value
        // Nothing was recorded: no microphone, and the recording is gone as if it never was.
        #expect(captures.count == 0)
        #expect(model.active == nil)
        #expect(model.recording(id) == nil)
        #expect(model.selection != id)
        #expect(!FileManager.default.fileExists(atPath: model.store.folder(for: id).path))
        #expect(work.jobs.first?.ended == true)
        #expect(model.recordingError == nil)
        #expect(model.canRecord)
    }

    @Test func aStopWhileAContinuedRecordingStartsLeavesItInterrupted() async throws {
        let store = RecordingStore(baseDirectory: fix.base)
        let recording = try await store.addRecording(title: "Onderbroken")
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).append(Array(speech[..<(5 * 16_000)]))
        let gate = Gate()
        let captures = Captures()
        let model = await model(gate, input: counting(captures))
        let continuing = Task { await model.continueRecording(recording.id) }
        try await fix.waitUntil { model.active != nil }
        let stopping = Task { await model.stopRecording() }
        try await fix.waitUntil { model.active?.isStopping == true }
        gate.letGo()
        await continuing.value
        await stopping.value
        // As it was before "Verder opnemen": interrupted, with the audio it had.
        #expect(captures.count == 0)
        #expect(model.active == nil)
        let left = try #require(model.recording(recording.id))
        #expect(model.isInterrupted(left))
        #expect(await model.recordedLength(of: recording.id) == 5)
        #expect(model.recordingError == nil)
    }

    /// Quit on the Mac awaits the Stop: it must not go on before the recording is over.
    @Test func aStopWhileItStartsIsAwaitedUntilItIsOver() async throws {
        let gate = Gate()
        let model = await model(gate)
        let starting = Task { await model.startRecording() }
        try await fix.waitUntil { model.active != nil }
        let done = Done()
        let stopping = Task {
            await model.stopRecording()
            done.on = true
        }
        try await fix.waitUntil { model.active?.isStopping == true }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!done.on, "not while it still starts")
        gate.letGo()
        await stopping.value
        #expect(model.active == nil)
        _ = await starting.value
    }

    /// A start that fails after a Stop ends the Stop too: Quit is never left waiting, and as the
    /// person asked to stop, it is gone as if stopped in time, with no error.
    @Test func aStopWhileAStartFailsIsNotLeftWaiting() async throws {
        let gate = Gate()
        let model = await model(gate, loads: false)
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        let starting = Task { await model.startRecording() }
        try await fix.waitUntil { model.active != nil }
        let id = try #require(model.active?.id)
        let stopping = Task { await model.stopRecording() }
        try await fix.waitUntil { model.active?.isStopping == true }
        gate.letGo()
        await stopping.value
        #expect(await starting.value == nil)
        #expect(model.active == nil)
        #expect(model.recordingError == nil)
        #expect(model.recording(id) == nil)
        #expect(work.jobs.first?.ended == true)
    }

    /// A start that fails without a Stop still says so.
    @Test func aStartThatFailsSaysSo() async throws {
        let model = await model(loads: false)
        #expect(await model.startRecording() == nil)
        #expect(model.active == nil)
        #expect(model.recordingError != nil)
    }

    /// A second Stop (Quit after Stop on the Mac) while it still starts waits as well.
    @Test func aSecondStopWhileItStartsWaitsToo() async throws {
        let gate = Gate()
        let model = await model(gate)
        let starting = Task { await model.startRecording() }
        try await fix.waitUntil { model.active != nil }
        let first = Task { await model.stopRecording() }
        try await fix.waitUntil { model.active?.isStopping == true }
        let done = Done()
        let second = Task {
            await model.stopRecording()
            done.on = true
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!done.on, "not while it still starts")
        gate.letGo()
        await second.value
        #expect(model.active == nil)
        await first.value
        _ = await starting.value
    }

    /// A Stop while a new recording starts shows its context: the recording is about to go.
    @Test func aStopWhileItStartsShowsTheContextOnIOS() async throws {
        let gate = Gate()
        let model = await model(gate)
        let context = model.currentContext.id
        let starting = Task { await model.startRecording() }
        try await fix.waitUntil { model.active != nil }
        let id = try #require(model.active?.id)
        let stopping = Task { await model.stopRecording() }
        try await fix.waitUntil { model.active?.isStopping == true }
        #if os(iOS)
        #expect(model.selection == context)
        #else
        #expect(model.selection == id)
        #endif
        gate.letGo()
        await stopping.value
        _ = await starting.value
        #expect(model.selection != id)
    }

    @Test func aRecordingThatHasStartedIsNoLongerStarting() async throws {
        let model = await model()
        await model.startRecording()
        #expect(model.active?.isStarting == false)
        model.pauseRecording()
        #expect(model.active?.isPaused == true)
        await model.stopRecording()
        #expect(model.active == nil)
    }

    @Test func stopShowsTheRecordingOnIOS() async throws {
        let model = await model()
        let id = try #require(await model.startRecording())
        // Something else shown meanwhile (a file opened in the app, say).
        let context = model.currentContext.id
        model.selection = context
        await model.stopRecording()
        #if os(iOS)
        // The record screen closes on its transcript (2c).
        #expect(model.selection == id)
        #else
        #expect(model.selection == context)
        #endif
    }

    @Test func theRowsFinishingProgressOnlyGoesForward() {
        var active = ActiveRecording(id: UUID())
        #expect(active.overallFinishingProgress == nil)
        active.lastWordsProgress = 0.5
        #expect(active.overallFinishingProgress == AppModel.lastWordsShare * 0.5)
        active.lastWordsProgress = 1
        #expect(active.overallFinishingProgress == AppModel.lastWordsShare)
        // The speakers begin: on from the last words, not back to 0 (the row names no step).
        active.speakerProgress = 0
        #expect(active.overallFinishingProgress == AppModel.lastWordsShare)
        active.speakerProgress = 0.5
        #expect(active.overallFinishingProgress == AppModel.lastWordsShare + (1 - AppModel.lastWordsShare) * 0.5)
        active.speakerProgress = 1
        #expect(active.overallFinishingProgress == 1)
    }

    /// The system's progress for the final pass is the row's.
    @Test func theFinishJobsProgressIsTheRows() async throws {
        let model = await model()
        let work = FakeBackgroundWork()
        model.backgroundWork = work
        await model.startRecording()
        await model.stopRecording()
        let progress = try #require(work.jobs.first?.progress)
        #expect(!progress.isEmpty)
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 <= $1 }, "\(progress)")
        #expect(progress.last == 1)
    }

    @Test func theFinishingProgressIsTheStepsOwn() {
        var active = ActiveRecording(id: UUID())
        #expect(active.finishingProgress == nil)
        active.lastWordsProgress = 0.7
        #expect(active.finishingProgress == 0.7)
        // Telling the speakers apart has begun: its own progress, from 0 (as on the Lock Screen).
        active.speakerProgress = 0
        #expect(active.finishingProgress == 0)
        active.speakerProgress = 0.4
        #expect(active.finishingProgress == 0.4)
    }

    @Test func theLengthOfAnInterruptedRecordingIsWhatIsOnDisk() async throws {
        let store = RecordingStore(baseDirectory: fix.base)
        let recording = try await store.addRecording(title: "Onderbroken")
        try AppendableAudioFile(url: store.analysisURL(for: recording.id)).append(Array(speech[..<(4 * 16_000)]))
        let model = await model()
        #expect(model.recording(recording.id)?.duration == 0)
        let length = try #require(await model.recordedLength(of: recording.id))
        #expect(abs(length - 4) < 0.001)
        #expect(await model.recordedLength(of: UUID()) == nil)
    }

    @Test func withoutSuggestionsNothingIsLookedFor() async throws {
        let llm = FakeLanguageModel()
        let models = ModelProvider(isDownloaded: { true }, load: { _ in .fake }).with(languageModel: llm)
        let model = AppModel(store: RecordingStore(baseDirectory: fix.base), models: models, input: .fake(speech, speed: 20))
        model.showsSuggestions = false
        await model.start()

        // After an import and after a recording: no search.
        let imported = try #require(await model.importFiles([try fix.wav()]).first)
        try await fix.waitUntil { model.recording(imported)?.state == .ready && model.queue.isEmpty }
        let recorded = try #require(await model.startRecording())
        await model.stopRecording()
        #expect(model.recording(recorded)?.state == .ready)
        #expect(model.suggestionQueue.isEmpty && model.suggesting == nil)

        // A word added to the list, the recording opened, "Zoeken in alle opnames": still none.
        let context = model.context(of: try #require(model.recording(imported))).id
        model.selection = imported
        model.addWord("worden", to: .context(context))
        model.bringUpToDate(imported)
        model.searchAll(in: context)
        #expect(model.suggestionQueue.isEmpty && model.suggesting == nil)
        #expect(model.contextSearch == nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(llm.prompts.isEmpty)
        #expect(model.suggestionQueue.isEmpty && model.suggesting == nil)
    }
}
