import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Word lists that change (WordChanges.swift, ADR 0010 sections 2 and 5). The fake engine writes
/// "woorden." over and over; with "worden" on a list, its scores make "worden." win.
@MainActor
struct WordChangeTests {
    let fix = FixTests()
    let defaults = UserDefaults(suiteName: "NoteTakerUIWords-\(UUID().uuidString)")!
    var store: RecordingStore { RecordingStore(baseDirectory: fix.base) }

    func model(
        engines: Engines = .fake, llm: FakeLanguageModel = FakeLanguageModel(available: false),
        input: AudioInput = .fake([])
    ) async -> AppModel {
        let models = ModelProvider(isDownloaded: { true }, load: { _ in engines }).with(languageModel: llm)
        let model = AppModel(store: store, models: models, input: input, defaults: defaults)
        await model.start()
        return model
    }

    /// Imports the 12 s file (into `context`, else the current one) and waits until it is
    /// transcribed and looked at.
    func imported(_ model: AppModel, context: UUID? = nil) async throws -> UUID {
        let id = try #require(await model.importFiles([try fix.wav()], context: context).first)
        try await fix.waitUntil { model.recording(id)?.state == .ready }
        try await idle(model)
        return id
    }

    func idle(_ model: AppModel) async throws {
        try await fix.waitUntil { model.suggesting == nil && model.suggestionQueue.isEmpty && model.queue.isEmpty }
    }

    func wordListSuggestions(_ model: AppModel, _ id: UUID) -> [Suggestion] {
        model.transcripts[id].map(Suggestions.list)?.filter { $0.kind == .wordList } ?? []
    }

    func texts(_ terms: [WordListTerm]?) -> Set<String> { Set((terms ?? []).map(\.text)) }

    /// Writes the transcript's words at these places differently (not as a person: they are not
    /// edited), so a list's alternatives can find them.
    func rewrite(_ model: AppModel, _ id: UUID, _ words: [Int: String]) async throws {
        var t = try #require(await model.transcript(for: id))
        var place = 0
        for s in t.segments.indices {
            for i in t.segments[s].sentences.indices {
                for w in t.segments[s].sentences[i].words.indices {
                    if let text = words[place] {
                        t.segments[s].sentences[i].words[w].text = text
                        t.segments[s].sentences[i].text = t.segments[s].sentences[i].words.map(\.text).joined(separator: " ")
                    }
                    place += 1
                }
            }
        }
        model.replaceTranscript(id, with: t, undo: nil, action: "")
    }

    @Test func aWordAddedToAFinishedRecordingIsLookedFor() async throws {
        let model = await model()
        let id = try await imported(model)
        #expect(model.isUpToDate(try #require(model.recording(id))))
        #expect(wordListSuggestions(model, id).isEmpty)

        model.addWord("worden", to: .recording(id))
        try await fix.waitUntil { !wordListSuggestions(model, id).isEmpty }
        try await idle(model)
        let found = wordListSuggestions(model, id)
        #expect(found.allSatisfy { $0.newText.lowercased() == "worden." })
        #expect(found.allSatisfy { SuggestionSource(label: $0.source) == .recording })
        let r = try #require(model.recording(id))
        #expect(texts(r.applied).contains("worden"))
        #expect(model.isUpToDate(r))
        await model.saved()
        #expect(texts(try #require(await store.all().first { $0.id == id }).applied).contains("worden"))
    }

    @Test func aContextWordIsLookedForWhenTheRecordingIsOpened() async throws {
        let model = await model()
        let id = try await imported(model)
        let context = model.context(of: try #require(model.recording(id))).id
        // Not the one shown: the context's word waits until the recording is opened.
        model.selection = context
        model.addWord("worden", to: .context(context))
        #expect(model.suggestionQueue.isEmpty && model.suggesting == nil)
        #expect(!model.isUpToDate(try #require(model.recording(id))))
        #expect(model.newWords(in: context) == 1)

        model.bringUpToDate(id) // what the view does when it is opened
        try await fix.waitUntil { !wordListSuggestions(model, id).isEmpty }
        try await idle(model)
        #expect(wordListSuggestions(model, id).allSatisfy { SuggestionSource(label: $0.source) == .context(context) })
        #expect(model.isUpToDate(try #require(model.recording(id))))
        #expect(model.newWords(in: context) == 0)

        // The one shown is brought up to date at once.
        model.selection = id
        model.addWord("woord", alternatives: ["woorden"], to: .context(context))
        #expect(!model.suggestionQueue.isEmpty || model.suggesting == id)
        try await idle(model)
        #expect(model.isUpToDate(try #require(model.recording(id))))
    }

    @Test func wordsAddedDuringARecordingAreUsedAndLookedForAfterwards() async throws {
        let capture = HeldCapture()
        let input = AudioInput(permission: { .granted }, requestPermission: { true }, makeCapture: { capture })
        let model = await model(input: input)
        let audio = syntheticAudio(seconds: 60, seed: 3)
        let id = try #require(await model.startRecording())
        try await fix.waitUntil { capture.isStarted }

        capture.send(audio[0..<(30 * 16_000)])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 30 && model.active?.status.backlog == 0 }
        model.addWord("worden", to: .recording(id))
        await model.pushingVocabulary?.value
        capture.send(audio[(30 * 16_000)...])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 60 }
        await model.stopRecording()
        let midway = model.recording(id)?.midway

        try await idle(model)
        let t = try #require(model.transcripts[id])
        // Used from the next utterance on: the segments from there have "worden.".
        let segments = t.segments.map { s in (s.id, s.sentences.flatMap(\.words).map(\.text)) }
        let from = try #require(segments.first { $0.1.contains { $0.lowercased() == "worden." } }?.0)
        #expect(segments.contains { $0.0 < from && $0.1.contains("woorden.") })
        #expect(!segments.contains { $0.0 >= from && $0.1.contains("woorden.") })
        if let midway { #expect(midway.map(\.fromSegment) == [from]) }
        // The part before is looked for afterwards, as suggestions.
        let found = wordListSuggestions(model, id)
        #expect(!found.isEmpty)
        let words = t.segments.flatMap { s in s.sentences.flatMap(\.words).map { _ in s.id } }
        #expect(found.allSatisfy { words[Int($0.first)] < from })
        let r = try #require(model.recording(id))
        #expect(texts(r.applied) == texts(model.merged(for: r)) && r.midway == nil)
    }

    @Test func aWordAddedWhileASearchRunsIsLookedForToo() async throws {
        let asr = HeldScoring()
        let model = await model(engines: Engines(asr: asr, vad: FakeVoiceActivityDetector()))
        let id = try await imported(model)
        try await rewrite(model, id, [2: "brood."])

        asr.hold()
        model.addWord("worden", to: .recording(id))
        try await fix.waitUntil { asr.waiting > 0 }
        #expect(model.suggesting == id)
        // Needs no scores: an alternative written as is.
        model.addWord("Notulist", alternatives: ["brood"], to: .recording(id))
        asr.release()
        try await fix.waitUntil { wordListSuggestions(model, id).contains { $0.newText == "Notulist." } }
        try await idle(model)
        #expect(wordListSuggestions(model, id).contains { $0.newText.lowercased() == "worden." })
        let r = try #require(model.recording(id))
        #expect(texts(r.applied) == ["worden", "Notulist"])
        #expect(model.isUpToDate(r))
    }

    @Test func aJustFinishedRecordingIsSearchedBeforeSearchAll() async throws {
        let asr = HeldScoring()
        let model = await model(
            engines: Engines(asr: asr, vad: FakeVoiceActivityDetector()), input: .fake(syntheticAudio(seconds: 5, seed: 3)))
        var ids: [UUID] = []
        for _ in 0..<3 { ids.append(try await imported(model)) }
        let algemeen = model.contexts[0].id
        let other = model.newContext(select: true)
        model.addWord("worden", to: .context(algemeen))

        asr.hold()
        model.searchAll(in: algemeen)
        try await fix.waitUntil { asr.waiting > 0 }
        let queued = model.suggestionQueue
        #expect(queued.count == 3 && Set(queued) == Set(ids) && model.suggesting == queued[0])

        // A recording in a context without words (nothing to score) stops meanwhile: it is next.
        let recorded = try #require(await model.startRecording(context: other))
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        await model.stopRecording()
        #expect(model.suggestionQueue == [queued[0], recorded, queued[1], queued[2]])

        asr.release()
        try await idle(model)
        #expect(model.contextSearch?.done == 3 && model.contextSearch?.isFinished == true)
        #expect(ids.allSatisfy { model.isUpToDate(model.recording($0)!) })
    }

    @Test func theRecordingOpenedIsSearchedNextAlsoWhenItWaits() async throws {
        let asr = HeldScoring()
        let model = await model(engines: Engines(asr: asr, vad: FakeVoiceActivityDetector()))
        for _ in 0..<3 { _ = try await imported(model) }
        let context = model.contexts[0].id
        model.selection = context
        model.addWord("worden", to: .context(context))

        asr.hold()
        model.searchAll(in: context)
        try await fix.waitUntil { asr.waiting > 0 }
        let queued = model.suggestionQueue
        try #require(queued.count == 3)
        let running = queued[0]
        // Opened while it waits behind the others: it is next (D40).
        model.bringUpToDate(queued[2])
        #expect(model.suggestionQueue == [running, queued[2], queued[1]])

        // Its own words change while it is searched: it is searched again next, not after the
        // rest of the context (D41).
        model.addWord("Notulist", alternatives: ["woord"], to: .recording(running))
        #expect(model.rerun.contains(running))
        // One scoring call at a time, until its second search (no scores needed) is done.
        for _ in 0..<500 where !texts(model.recording(running)?.applied).contains("Notulist") {
            asr.releaseOne()
            try await Task.sleep(for: .milliseconds(10))
        }
        let applied = texts(model.recording(running)?.applied)
        #expect(applied.contains("Notulist"))
        try await fix.waitUntil { model.suggesting == queued[2] && asr.waiting > 0 }
        #expect(!model.isUpToDate(model.recording(queued[2])!) && !model.isUpToDate(model.recording(queued[1])!))

        asr.release()
        try await idle(model)
        #expect(queued.allSatisfy { model.isUpToDate(model.recording($0)!) })
        #expect(texts(model.recording(running)?.applied) == ["Notulist", "worden"])
    }

    @Test func movingARecordingBringsItUpToDate() async throws {
        let model = await model()
        let id = try await imported(model)
        let other = model.newContext(select: true)
        model.addWord("worden", to: .context(other))
        #expect(model.suggestionQueue.isEmpty)

        model.moveRecording(id, to: other)
        try await fix.waitUntil { !wordListSuggestions(model, id).isEmpty }
        try await idle(model)
        #expect(wordListSuggestions(model, id).allSatisfy { SuggestionSource(label: $0.source) == .context(other) })
        #expect(model.isUpToDate(try #require(model.recording(id))))
    }

    @Test func searchAllGoesThroughTheContextAndCanBeStopped() async throws {
        let asr = HeldScoring()
        let model = await model(engines: Engines(asr: asr, vad: FakeVoiceActivityDetector()))
        var ids: [UUID] = []
        for _ in 0..<4 { ids.append(try await imported(model)) }
        let context = model.contexts[0].id
        model.selection = context
        model.addWord("worden", to: .context(context))
        model.bringUpToDate(ids[0])
        try await idle(model)
        #expect(model.newWords(in: context) == 1)

        asr.hold()
        model.searchAll(in: context)
        var search = try #require(model.contextSearch)
        #expect(search.context == context && search.ids.count == 4 && search.done == 1 && search.found == 0)
        try await fix.waitUntil { asr.waiting > 0 }
        // Deleted while it waits: it counts as done too.
        let deleted = try #require(model.suggestionQueue.last)
        await model.delete(deleted)
        #expect(model.contextSearch?.done == 2)
        asr.release()
        try await idle(model)
        search = try #require(model.contextSearch)
        #expect(search.done == 4 && search.isFinished && search.found > 0)
        #expect(model.newWords(in: context) == 0)

        // Stopped: nothing more is searched, and the word stays new (a new alternative counts as
        // added).
        let worden = try #require(model.context(context)?.terms.first)
        model.updateWord(worden.id, in: .context(context), text: "worden", alternatives: ["woorde"])
        #expect(model.newWords(in: context) == 1)
        asr.hold()
        model.searchAll(in: context)
        try await fix.waitUntil { asr.waiting > 0 }
        model.stopSearchAll()
        #expect(model.contextSearch == nil)
        #expect(model.suggestionQueue.allSatisfy { $0 == model.suggesting })
        asr.release()
        try await idle(model)
        #expect(model.newWords(in: context) == 1)
    }

    @Test func stoppingSearchAllLetsASearchWithTheModelFinish() async throws {
        let asr = HeldScoring()
        let llm = FakeLanguageModel()
        let model = await model(engines: Engines(asr: asr, vad: FakeVoiceActivityDetector()), llm: llm)
        let id = try await imported(model)
        let context = model.contexts[0].id
        model.selection = context
        model.addWord("worden", to: .context(context))
        let asked = llm.jobs.count

        // "Suggesties zoeken", then "Zoeken in alle opnames" and "Stoppen" while it runs.
        asr.hold()
        model.findSuggestions(id)
        try await fix.waitUntil { asr.waiting > 0 }
        model.searchAll(in: context)
        #expect(model.contextSearch?.waiting == [id])
        model.stopSearchAll()
        asr.release()
        try await idle(model)
        #expect(llm.jobs.count > asked)
        #expect(model.isUpToDate(try #require(model.recording(id))))
    }

    @Test func newWordsCountsTheContextsWordsNotYetLookedFor() async throws {
        let model = await model()
        _ = try await imported(model)
        _ = try await imported(model)
        let context = model.contexts[0].id
        #expect(model.newWords(in: context) == 0)
        model.selection = context
        model.addWords([WordListTerm(text: "worden"), WordListTerm(text: "Notulist", alternatives: ["woord"])], to: .context(context))
        #expect(model.newWords(in: context) == 2)
        model.searchAll(in: context)
        try await idle(model)
        #expect(model.newWords(in: context) == 0)
    }

    @Test func acceptAllTakesOnlyWordListSuggestionsInOneStep() async throws {
        let model = await model(llm: FakeLanguageModel(fixes: [("woordem", "woorden")]))
        let id = try await imported(model)
        try await rewrite(model, id, [0: "kaas.", 2: "woordem."])
        model.addWord("Notulist", alternatives: ["kaas"], to: .recording(id))
        try await idle(model)
        model.findSuggestions(id)
        try await fix.waitUntil { model.suggesting == id || model.suggestionQueue.isEmpty }
        try await idle(model)
        let before = try #require(model.transcripts[id])
        let found = Suggestions.list(before)
        #expect(Set(found.map(\.kind)) == [.wordList, .model])

        let undo = fix.undoManager()
        await fix.step(undo) { await model.acceptWordListSuggestions(id, undo: undo) }
        #expect(fix.words(model, id)[0].text == "Notulist." && fix.words(model, id)[0].edited)
        #expect(Suggestions.list(model.transcripts[id]!).map(\.kind) == [.model])
        #expect(["Alles overnemen", "Accept All"].contains(undo.undoActionName))
        undo.undo()
        #expect(model.transcripts[id] == before)
    }

    @Test func aWordSaidInTwoRecordingsIsSuggestedForTheContext() async throws {
        let model = await model()
        let context = model.contexts[0].id
        var ids: [UUID] = []
        for _ in 0..<2 {
            let id = try await imported(model)
            model.addWord("Wijnholds", alternatives: ["woorden"], to: .recording(id))
            try await idle(model)
            #expect(model.wordSuggestions(for: context).isEmpty)
            await model.acceptWordListSuggestions(id)
            #expect(texts(model.recording(id)?.spoken) == ["Wijnholds"])
            ids.append(id)
        }
        let word = try #require(model.wordSuggestions(for: context).first)
        #expect(word.text == "Wijnholds" && word.alternatives == ["woorden"] && word.recordings == 2)
        #expect(model.wordSuggestions(after: ids[0]) == [word])

        // Ignored: not suggested again, also after a relaunch.
        let undo = fix.undoManager()
        await fix.step(undo) { model.dismissWordSuggestion(word, undo: undo) }
        #expect(model.wordSuggestions(for: context).isEmpty)
        #expect(["Woord negeren", "Ignore Word"].contains(undo.undoActionName))
        await model.saved()
        let relaunched = await self.model()
        #expect(relaunched.wordSuggestions(for: context).isEmpty)
        #expect(relaunched.context(context)?.dismissed == ["Wijnholds"])

        // Added: on the context's list, with its other spelling, and no longer suggested.
        undo.undo()
        #expect(model.wordSuggestions(for: context) == [word])
        model.addWordSuggestion(word)
        let term = try #require(model.context(context)?.terms.first { $0.text == "Wijnholds" })
        #expect(term.alternatives == ["woorden"])
        #expect(model.wordSuggestions(for: context).isEmpty)
    }

    @Test func theModelIsAskedOnlyAfterATranscription() async throws {
        let llm = FakeLanguageModel()
        let model = await model(llm: llm)
        let id = try await imported(model)
        let asked = llm.jobs.count
        #expect(asked > 0)
        model.addWord("worden", to: .recording(id))
        try await idle(model)
        model.addWord("Notulist", alternatives: ["woord"], to: .context(model.contexts[0].id))
        model.bringUpToDate(id)
        try await idle(model)
        #expect(!wordListSuggestions(model, id).isEmpty)
        #expect(llm.jobs.count == asked)
    }
}

/// A microphone the test speaks into: chunks come only when sent.
final class HeldCapture: AudioCapture, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<[Float], Error>.Continuation?

    var isStarted: Bool { lock.withLock { continuation != nil } }

    func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        lock.withLock { self.continuation = continuation }
        return stream
    }

    /// In 100 ms chunks, as the microphone does.
    func send(_ samples: ArraySlice<Float>) {
        let continuation = lock.withLock { self.continuation }
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + 1_600, samples.endIndex)
            continuation?.yield(Array(samples[i..<end]))
            i = end
        }
    }

    func pause() {}
    func resume() throws {}
    func stop() { lock.withLock { continuation }?.finish() }
}

/// The fake engine, whose scoring can be held until released.
final class HeldScoring: AsrEngine, @unchecked Sendable {
    private let inner = FakeAsrEngine()
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// How many scoring calls are waiting.
    var waiting: Int { lock.withLock { waiters.count } }

    func hold() { lock.withLock { held = true } }

    /// Lets the first scoring call waiting go on; the rest stay held.
    func releaseOne() {
        let first = lock.withLock { waiters.isEmpty ? nil : waiters.removeFirst() }
        first?.resume()
    }

    func release() {
        let waiters = lock.withLock {
            held = false
            defer { self.waiters = [] }
            return self.waiters
        }
        for w in waiters { w.resume() }
    }

    func transcribe(_ samples: [Float]) async throws -> AsrResult { try await inner.transcribe(samples) }

    var tokenPieces: [String] { inner.tokenPieces }

    func score(_ job: ScoreJob, audio: [Float]) async throws -> [[SequenceScores]] {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock {
                if held { waiters.append(c) }
                return held
            }
            if !wait { c.resume() }
        }
        return try await inner.score(job, audio: audio)
    }
}
