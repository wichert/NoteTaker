import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// The words of a meeting's documents (Documents.swift, ADR 0010 sections 3 and 4): read on this
/// Mac, found by the core's rules at once and by the model later, put on a list with the file
/// name as their source, at most 300 per recording.
@MainActor
struct DocumentIntakeTests {
    let fix = FixTests()
    let defaults = UserDefaults(suiteName: "NoteTakerUIDocs-\(UUID().uuidString)")!
    var store: RecordingStore { RecordingStore(baseDirectory: fix.base) }

    /// Without the speech model's pieces (the rule for words it doesn't know is off), so the words
    /// found do not depend on whether the engines have loaded yet.
    nonisolated static let noPieces = Engines(asr: NoPiecesAsr(), vad: FakeVoiceActivityDetector())

    func model(
        engines: Engines = noPieces, llm: any LanguageModel = FakeLanguageModel(available: false),
        input: AudioInput = .fake([])
    ) async -> AppModel {
        let models = ModelProvider(isDownloaded: { true }, load: { _ in engines }).with(languageModel: llm)
        let model = AppModel(store: store, models: models, input: input, defaults: defaults)
        await model.start()
        return model
    }

    func imported(_ model: AppModel) async throws -> UUID {
        let id = try #require(await model.importFiles([try fix.wav()]).first)
        try await fix.waitUntil { model.recording(id)?.state == .ready }
        try await idle(model)
        return id
    }

    func idle(_ model: AppModel) async throws {
        try await fix.waitUntil { model.suggesting == nil && model.suggestionQueue.isEmpty && model.queue.isEmpty }
    }

    /// A document written for the test (and only there).
    func write(_ name: String, _ text: String) throws -> URL {
        try FileManager.default.createDirectory(at: fix.base, withIntermediateDirectories: true)
        let url = fix.base.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static let agenda = """
        Agenda stuurgroep Zuidrand
        Vandaag praten we met Rijkswaterstaat over de planning.
        Daarna spreekt Marieke van der Steen over de AERIUS-berekening.
        Schonauwen krijgt een bewonersavond.
        """

    /// `count` made-up names, one per sentence, starting with `tag` (so two documents differ).
    static func names(_ count: Int, _ tag: String) -> [String] {
        let s = ["ka", "lo", "mi", "re", "su", "to", "va", "ne", "pi", "do", "ru", "se", "fa", "gu", "ze", "bo", "li", "ta", "we", "ho"]
        return (0..<count).map { "\(tag.capitalized)\(s[$0 / 20])\(s[$0 % 20])n" }
    }

    static func document(_ names: [String]) -> String {
        names.map { "Wij zien \($0) hier." }.joined(separator: "\n")
    }

    func found(_ model: AppModel, _ name: String, _ target: AppModel.WordTarget) -> AppModel.DocumentEntry? {
        model.document(named: name, for: target)
    }

    func texts(_ terms: [WordListTerm]?) -> Set<String> { Set((terms ?? []).map(\.text)) }
    func own(_ model: AppModel, _ id: UUID) -> Set<String> { texts(model.recording(id)?.words) }
    func listed(_ model: AppModel, _ context: UUID) -> Set<String> { texts(model.context(context)?.terms) }

    @Test func wordsFromADocumentGoOnTheRecordingsOwnList() async throws {
        let model = await model()
        let id = try await imported(model)
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.state == .found }

        let words = try #require(model.recording(id)?.words)
        #expect(texts(words).isSuperset(of: ["Rijkswaterstaat", "AERIUS-berekening"]))
        #expect(words.allSatisfy { $0.source == "agenda.txt" && $0.alternatives.isEmpty })
        #expect(model.documentNames(of: .recording(id)).map(\.name) == ["agenda.txt"])
        #expect(model.documentNames(of: .recording(id)).first?.count == words.count)
        try await idle(model)
        await model.saved()
        let stored = try #require(await store.all().first { $0.id == id })
        #expect(stored.words?.first { $0.text == "Rijkswaterstaat" }?.source == "agenda.txt")
        // Only the words are kept: no file of the recording has the document's text.
        let folder = store.audioURL(for: stored).deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: file)
            #expect(data.range(of: Data("bewonersavond".utf8)) == nil, "\(file.lastPathComponent)")
        }
    }

    @Test func aWordOnTheContextsListIsNotAddedAgain() async throws {
        let model = await model()
        let id = try await imported(model)
        let context = try #require(model.recording(id).map { model.context(of: $0).id })
        model.addWord("Rijkswaterstaat", to: .context(context))
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.state == .found }

        #expect(own(model, id).contains("AERIUS-berekening"))
        #expect(!own(model, id).contains("Rijkswaterstaat"))
        #expect(listed(model, context).contains("Rijkswaterstaat"))
        // Shown as used, from the context's list, and not to be taken off here.
        let entry = try #require(found(model, "agenda.txt", .recording(id)))
        #expect(model.isIncluded("Rijkswaterstaat", in: entry))
        #expect(model.contextListing("Rijkswaterstaat", in: entry)?.id == context)
        #expect(model.contextListing("AERIUS-berekening", in: entry) == nil)
        // Ticking it on again does not add it either.
        model.setWord("Rijkswaterstaat", included: true, in: entry.id)
        #expect(!own(model, id).contains("Rijkswaterstaat"))
    }

    @Test func anEmailsWordsGoOnTheListToo() async throws {
        let model = await model()
        let id = try await imported(model)
        let mail = """
            From: Marieke van der Steen <marieke@example.nl>
            Subject: Stuurgroep Zuidrand
            Content-Type: text/plain; charset=utf-8

            Vandaag praten we met Rijkswaterstaat over Schonauwen.
            """.replacingOccurrences(of: "\n", with: "\r\n")
        model.addDocuments([try write("uitnodiging.eml", mail)], to: .recording(id))
        try await fix.waitUntil { found(model, "uitnodiging.eml", .recording(id))?.state == .found }
        #expect(own(model, id).isSuperset(of: ["Rijkswaterstaat", "Schonauwen"]))
        #expect(model.recording(id)?.words?.allSatisfy { $0.source == "uitnodiging.eml" } == true)
        try await idle(model)
    }

    @Test func aWordTakenOffWhileTheModelLooksStaysOff() async throws {
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        let model = await model(llm: llm)
        let id = try await imported(model)
        llm.hold()
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))
        try await fix.waitUntil { llm.waiting > 0 }
        // In the table, not with the document's checkbox.
        let ids = Set(model.words(of: .recording(id)).filter { $0.text == "Rijkswaterstaat" }.map(\.id))
        #expect(ids.count == 1)
        model.removeWords(ids, from: .recording(id))

        llm.release()
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.searchingMore == false }
        #expect(own(model, id).contains("Schonauwen"))
        #expect(!own(model, id).contains("Rijkswaterstaat"))
        try await idle(model)
    }

    @Test func deletingARecordingStopsItsDocuments() async throws {
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        let model = await model(llm: llm)
        let id = try await imported(model)
        llm.hold()
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))
        model.prepare = .words(id)
        try await fix.waitUntil { llm.waiting > 0 }

        await model.delete(id)
        #expect(model.documents.isEmpty && model.prepare == nil)
        llm.release()
        try await idle(model)
        #expect(model.recording(id) == nil && model.documents.isEmpty)
    }

    @Test func theModelsWordsArriveLater() async throws {
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        let model = await model(llm: llm)
        let id = try await imported(model)
        llm.hold()
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))

        // The rules' words at once; the model is still looking.
        try await fix.waitUntil { llm.waiting > 0 }
        let entry = try #require(found(model, "agenda.txt", .recording(id)))
        #expect(entry.state == .found && entry.searchingMore)
        #expect(own(model, id).contains("Rijkswaterstaat"))
        #expect(!own(model, id).contains("Schonauwen"))

        llm.release()
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.searchingMore == false }
        let schonauwen = model.recording(id)?.words?.first { $0.text == "Schonauwen" }
        #expect(schonauwen?.source == "agenda.txt")
        // The import's search asked for fixes; the document for its terms.
        #expect(llm.inner.jobs.contains { $0.kind == .terms })
        try await idle(model)
    }

    @Test func aDocumentThatCannotBeReadIsNamedAndStopsNothing() async throws {
        let capture = HeldCapture()
        let model = await model(input: AudioInput(permission: { .granted }, requestPermission: { true }, makeCapture: { capture }))
        let context = model.newContext(select: false)
        let key = try write("notulen.key", "not a keynote file")

        // Not recording: a message names it.
        model.addDocuments([key], to: .context(context))
        try await fix.waitUntil { found(model, "notulen.key", .context(context))?.state == .failed }
        // In an alert of its own, not "Opnemen"'s.
        #expect(model.documentError?.contains("notulen.key") == true && model.recordingError == nil)
        #expect(model.context(context)?.terms.isEmpty == true)
        model.documentError = nil

        // Recording: the screen says so, and the recording and the other document go on.
        model.documentNoteShownFor = .seconds(3_600) // a busy machine may look late
        let id = try #require(await model.startRecording())
        model.addDocuments([key, try write("agenda.txt", Self.agenda)], to: .recording(id))
        try await fix.waitUntil {
            found(model, "notulen.key", .recording(id))?.state == .failed
                && found(model, "agenda.txt", .recording(id))?.state == .found
        }
        #expect(model.active?.id == id && model.recordingError == nil && model.documentError == nil)
        #expect(own(model, id).contains("Rijkswaterstaat"))
        #expect(model.documentNames(of: .recording(id)).first { $0.name == "notulen.key" }?.count == 0)
        // The last note: either of the two, whichever was quicker.
        #expect(model.active?.documentNote != nil)
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
    }

    @Test func documentWordsAreCappedAt300() async throws {
        let model = await model()
        let id = try await imported(model)
        model.addDocuments([try write("leden.txt", Self.document(Self.names(350, "ber")))], to: .recording(id))
        try await fix.waitUntil { found(model, "leden.txt", .recording(id))?.state == .found }
        #expect(model.recording(id)?.words?.count == AppModel.maxDocumentWords)

        // A second document finds no room; a word typed by a person doesn't count.
        model.addDocuments([try write("bijlage.txt", Self.document(Self.names(50, "dor")))], to: .recording(id))
        try await fix.waitUntil { found(model, "bijlage.txt", .recording(id))?.state == .found }
        #expect(model.recording(id)?.words?.count == 300)
        #expect(model.recording(id)?.words?.contains { $0.source == "bijlage.txt" } == false)
        model.addWord("Zelfgetypt", to: .recording(id))
        #expect(model.recording(id)?.words?.count == 301)
        try await idle(model)
    }

    @Test func aDocumentStillBeingReadWhenTheRecordingStartsAddsToTheRecording() async throws {
        let capture = HeldCapture()
        let llm = HeldLanguageModel(FakeLanguageModel(terms: ["Schonauwen"]))
        llm.hold()
        let model = await model(
            llm: llm,
            input: AudioInput(
                permission: { .granted }, requestPermission: { true }, makeCapture: { capture },
                makeMeetingCapture: { MeetingCapture(microphone: capture, system: FakeAudioCapture(samples: [])) }))
        model.prepareRecording(meeting: true)
        guard case .draft(let draft) = model.prepare else { throw CancellationError() }
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .draft(draft.id))
        try await fix.waitUntil { llm.waiting > 0 }

        await model.startPrepared()
        let id = try #require(model.active?.id)
        llm.release()
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.searchingMore == false }
        #expect(own(model, id).isSuperset(of: ["Rijkswaterstaat", "Schonauwen"]))
        // The draft is gone, and nothing is left for it.
        #expect(model.draft(draft.id) == nil && model.words(of: .draft(draft.id)).isEmpty)
        #expect(!model.documents.contains { $0.targets.contains(.draft(draft.id)) })
        await model.stopRecording()
        try await idle(model)
    }

    @Test func aDocumentDoesNotPushOutEarlierWords() async throws {
        let model = await model()
        let id = try await imported(model)
        let earlier = Self.names(290, "ber").map { WordListTerm(text: $0, source: "eerder.pdf") }
        model.addWords(earlier, to: .recording(id))
        model.addDocuments([try write("nieuw.txt", Self.document(Self.names(30, "dor")))], to: .recording(id))
        try await fix.waitUntil { found(model, "nieuw.txt", .recording(id))?.state == .found }

        let words = try #require(model.recording(id)?.words)
        #expect(words.count == 300)
        #expect(words.count { $0.source == "nieuw.txt" } == 10)
        #expect(texts(words).isSuperset(of: Set(earlier.map(\.text))))
        // The sheet still lists all 30 found, with 10 of them ticked.
        let entry = try #require(found(model, "nieuw.txt", .recording(id)))
        #expect(entry.found.count == 30)
        #expect(entry.found.count { model.isIncluded($0.text, in: entry) } == 10)
        try await idle(model)
    }

    @Test func removingADocumentRemovesItsWords() async throws {
        let model = await model()
        let id = try await imported(model)
        model.addDocuments([try write("agenda.txt", Self.agenda)], to: .recording(id))
        try await fix.waitUntil { found(model, "agenda.txt", .recording(id))?.state == .found }
        model.addWord("Zelfgetypt", to: .recording(id))

        // A word unticked goes; ticked again, it is back.
        let entry = try #require(found(model, "agenda.txt", .recording(id)))
        model.setWord("Rijkswaterstaat", included: false, in: entry.id)
        #expect(!own(model, id).contains("Rijkswaterstaat"))
        model.setWord("Rijkswaterstaat", included: true, in: entry.id)
        #expect(own(model, id).contains("Rijkswaterstaat"))

        model.removeDocument(named: "agenda.txt", from: .recording(id))
        #expect(own(model, id) == ["Zelfgetypt"])
        #expect(found(model, "agenda.txt", .recording(id)) == nil)
        #expect(model.documentNames(of: .recording(id)).isEmpty)
        try await idle(model)
    }

    @Test func wordsFoundDuringARecordingAreUsedFromThen() async throws {
        let capture = HeldCapture()
        let model = await model(
            engines: .fake, input: AudioInput(permission: { .granted }, requestPermission: { true }, makeCapture: { capture }))
        let audio = syntheticAudio(seconds: 60, seed: 3)
        let id = try #require(await model.startRecording())
        try await fix.waitUntil { capture.isStarted && !model.tokenPieces.isEmpty }

        capture.send(audio[0..<(30 * 16_000)])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 30 && model.active?.status.backlog == 0 }
        model.documentNoteShownFor = .seconds(3_600) // a busy machine may look late
        model.addDocuments([try write("dia.txt", "Morgen gaan we naar Woerden met de trein.")], to: .recording(id))
        try await fix.waitUntil { model.active?.documentNote != nil }
        let note = try #require(model.active?.documentNote)
        #expect(note.name == "dia.txt" && note.count >= 1 && !note.failed)
        #expect(own(model, id).contains("Woerden"))
        await model.pushingVocabulary?.value
        capture.send(audio[(30 * 16_000)...])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 60 }
        await model.stopRecording()

        // From the next utterance on, the core has the word.
        let t = try #require(await model.transcript(for: id))
        let words = t.segments.flatMap { $0.sentences.flatMap(\.words).map(\.text) }
        #expect(words.contains("Woerden."))
        try await idle(model)
    }

    @Test func aDocumentsWordsComeInOneSave() async throws {
        let capture = HeldCapture()
        let llm = HeldLanguageModel(FakeLanguageModel())
        let model = await model(
            engines: .fake, llm: llm,
            input: AudioInput(permission: { .granted }, requestPermission: { true }, makeCapture: { capture }))
        let audio = syntheticAudio(seconds: 60, seed: 3)
        let id = try #require(await model.startRecording())
        try await fix.waitUntil { capture.isStarted && !model.tokenPieces.isEmpty }
        capture.send(audio[0..<(30 * 16_000)])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 30 && model.active?.status.backlog == 0 }

        let before = model.storeUpdates
        let names = Self.names(40, "ber")
        model.addDocuments([try write("leden.txt", Self.document(names))], to: .recording(id))
        try await fix.waitUntil {
            found(model, "leden.txt", .recording(id))?.state == .found
                && found(model, "leden.txt", .recording(id))?.searchingMore == false
        }
        #expect(own(model, id) == Set(names))
        #expect(model.storeUpdates == before + 1)
        await model.pushingVocabulary?.value
        capture.send(audio[(30 * 16_000)...])
        try await fix.waitUntil { (model.active?.status.duration ?? 0) >= 60 }

        // The search after the recording waits for the model: until then, the words added
        // midway are as the recording left them.
        llm.hold()
        await model.stopRecording()
        try await fix.waitUntil { llm.waiting > 0 }
        let midway = try #require(model.recording(id)?.midway)
        #expect(midway.count == 40)
        #expect(Set(midway.map(\.fromSegment)).count == 1)
        llm.release()
        try await idle(model)
    }

    @Test func aContextGetsADocumentsWords() async throws {
        let model = await model()
        let context = model.newContext(select: false)
        model.addDocuments([try write("projectplan.txt", Self.agenda)], to: .context(context))
        try await fix.waitUntil { found(model, "projectplan.txt", .context(context))?.state == .found }
        #expect(model.context(context)?.terms.first { $0.text == "Rijkswaterstaat" }?.source == "projectplan.txt")
        await model.saved()

        let again = await self.model()
        #expect(again.context(context)?.terms.first { $0.text == "Rijkswaterstaat" }?.source == "projectplan.txt")
        // After a relaunch, the document is known by its words' source.
        #expect(again.documentNames(of: .context(context)).map(\.name) == ["projectplan.txt"])
    }

    @Test func aContextsDocumentWordsAreRemovedTogether() async throws {
        let model = await model()
        let undo = fix.undoManager()
        let context = model.newContext(select: false)
        model.addDocuments(
            [try write("agenda.txt", Self.agenda), try write("leden.txt", Self.document(Self.names(5, "ber")))],
            to: .context(context))
        try await fix.waitUntil {
            found(model, "agenda.txt", .context(context))?.state == .found
                && found(model, "leden.txt", .context(context))?.state == .found
        }
        model.addWord("Zelfgetypt", to: .context(context))
        let all = listed(model, context)

        await fix.step(undo) { model.removeDocument(named: "agenda.txt", from: .context(context), undo: undo) }
        let left = try #require(model.context(context)?.terms)
        #expect(texts(left) == Set(Self.names(5, "ber")).union(["Zelfgetypt"]))
        #expect(["Stuk verwijderen", "Remove Document"].contains(undo.undoActionName))
        undo.undo()
        #expect(listed(model, context) == all)
    }
}

/// The fake engine without token pieces.
struct NoPiecesAsr: AsrEngine {
    private let inner = FakeAsrEngine()
    func transcribe(_ samples: [Float]) async throws -> AsrResult { try await inner.transcribe(samples) }
    var tokenPieces: [String] { [] }
}

/// A language model whose answers can be held until released.
final class HeldLanguageModel: LanguageModel, @unchecked Sendable {
    let inner: FakeLanguageModel
    private let lock = NSLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(_ inner: FakeLanguageModel) { self.inner = inner }

    /// How many questions are waiting.
    var waiting: Int { lock.withLock { waiters.count } }

    func hold() { lock.withLock { held = true } }

    func release() {
        let waiters = lock.withLock {
            held = false
            defer { self.waiters = [] }
            return self.waiters
        }
        for w in waiters { w.resume() }
    }

    func isAvailable(for language: SpokenLanguage) -> Bool { inner.isAvailable(for: language) }

    func answer(_ job: LlmJob) async -> LlmAnswer {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let wait = lock.withLock {
                if held { waiters.append(c) }
                return held
            }
            if !wait { c.resume() }
        }
        return await inner.answer(job)
    }
}
