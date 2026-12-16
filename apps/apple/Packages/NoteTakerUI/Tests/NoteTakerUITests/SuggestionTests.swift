import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Suggestions after a recording (AppModel.findSuggestions, ADR 0007), with a fake language
/// model. The fake engine writes "woorden." over and over.
@MainActor
struct SuggestionTests {
    let fix = FixTests()

    func imported(_ llm: FakeLanguageModel) async throws -> (AppModel, UUID) {
        let url = try fix.wav()
        let model = AppModel(store: RecordingStore(baseDirectory: fix.base), models: .fake.with(languageModel: llm))
        await model.start()
        let id = try #require(await model.importFiles([url]).first)
        try await fix.waitUntil { model.recording(id)?.state == .ready }
        return (model, id)
    }

    func idle(_ model: AppModel) async throws {
        try await fix.waitUntil { model.suggesting == nil && model.suggestionQueue.isEmpty }
    }

    /// Word 2 written as "woordem." (not by a person), for the model to find.
    func misheard(_ model: AppModel, _ id: UUID) async throws {
        var t = try #require(await model.transcript(for: id))
        t.segments[0].sentences[2].words[0].text = "woordem."
        t.segments[0].sentences[2].text = "woordem."
        model.replaceTranscript(id, with: t, undo: nil, action: "")
    }

    @Test func anImportIsLookedAtAfterwards() async throws {
        let llm = FakeLanguageModel()
        let (model, id) = try await imported(llm)
        try await fix.waitUntil { !llm.prompts.isEmpty }
        try await idle(model)
        #expect(llm.prompts[0].contains("woorden."))
        #expect(Suggestions.list(try #require(model.transcripts[id])).isEmpty)
    }

    @Test func aSuggestionIsTakenOverIgnoredAndUndone() async throws {
        let llm = FakeLanguageModel(fixes: [("woordem", "woorden")])
        let (model, id) = try await imported(llm)
        try await idle(model)
        try #require(fix.words(model, id).count >= 4)
        try await misheard(model, id)
        let before = try #require(model.transcripts[id])
        model.findSuggestions(id)
        try await fix.waitUntil { model.suggesting == id || !Suggestions.list(model.transcripts[id]!).isEmpty }
        try await idle(model)
        let found = Suggestions.list(try #require(model.transcripts[id]))
        #expect(found.map(\.oldText) == ["woordem."])
        #expect(found.map(\.newText) == ["Woorden."])  // it starts a sentence
        #expect(found.first?.first == 2)

        // Taken over: written, locked, one undo step.
        let undo = fix.undoManager()
        await fix.step(undo) { await model.acceptSuggestion(id, suggestion: found[0].id, undo: undo) }
        #expect(fix.words(model, id)[2].text == "Woorden.")
        #expect(fix.words(model, id)[2].edited)
        #expect(Suggestions.list(model.transcripts[id]!).isEmpty)
        #expect(["Suggestie overnemen", "Accept Suggestion"].contains(undo.undoActionName))
        undo.undo()
        #expect(Suggestions.list(model.transcripts[id]!).count == 1)
        #expect(fix.words(model, id)[2].text == "woordem.")

        // Ignored: gone, and not made again.
        await fix.step(undo) { await model.dismissSuggestion(id, suggestion: found[0].id, undo: undo) }
        #expect(Suggestions.list(model.transcripts[id]!).isEmpty)
        model.findSuggestions(id)
        try await fix.waitUntil { model.suggesting == id || model.suggestionQueue.isEmpty }
        try await idle(model)
        #expect(Suggestions.list(model.transcripts[id]!).isEmpty)
        #expect(model.transcripts[id]?.dismissed.count == 1)
        #expect(model.transcripts[id] != before)

        // All of it is on disk.
        await model.saved()
        #expect(try await model.store.transcript(for: id) == model.transcripts[id])
    }

    @Test(arguments: [false, true])
    func englishRecordingsUseTheModelOnlyIfItSpeaksEnglish(speaksEnglish: Bool) async throws {
        let llm = FakeLanguageModel(languages: speaksEnglish ? [.nl, .en] : [.nl])
        let url = try fix.wav()
        let defaults = UserDefaults(suiteName: "NoteTakerUISuggest-\(UUID().uuidString)")!
        let model = AppModel(
            store: RecordingStore(baseDirectory: fix.base), models: .fake.with(languageModel: llm), defaults: defaults)
        await model.start()
        let english = model.newContext()
        model.setLanguage(.en, of: english)
        let id = try #require(await model.importFiles([url], context: english).first)
        try await fix.waitUntil { model.recording(id)?.state == .ready }
        try await idle(model)
        let recording = try #require(model.recording(id))
        #expect(recording.spokenLanguage == .en)
        #expect(model.canSuggestWords(for: recording) == speaksEnglish)
        #expect(llm.jobs.isEmpty == !speaksEnglish)
        #expect(llm.jobs.allSatisfy { $0.language == .en })
        // A Dutch recording is looked at either way.
        let dutch = try #require(await model.importFiles([url], context: model.contexts[0].id).first)
        try await fix.waitUntil { model.recording(dutch)?.state == .ready }
        try await idle(model)
        #expect(model.canSuggestWords(for: try #require(model.recording(dutch))))
        #expect(llm.jobs.contains { $0.language == .nl })
    }

    @Test func aPersonsFixResolvesTheSuggestion() async throws {
        let llm = FakeLanguageModel(fixes: [("woordem", "woorden")])
        let (model, id) = try await imported(llm)
        try await idle(model)
        try #require(fix.words(model, id).count >= 4)
        try await misheard(model, id)
        model.findSuggestions(id)
        try await fix.waitUntil { model.suggesting == id || !Suggestions.list(model.transcripts[id]!).isEmpty }
        try await idle(model)
        try #require(Suggestions.list(try #require(model.transcripts[id])).count == 1)

        // Written another way than suggested: the suggestion is gone, not ignored.
        let undo = fix.undoManager()
        await fix.step(undo) {
            await model.applyFix(
                id, edit: Edit(first: 2, count: 1, text: "worden.", wrong: "woordem", right: "worden"), undo: undo)
        }
        #expect(Suggestions.list(model.transcripts[id]!).isEmpty)
        #expect(model.transcripts[id]?.suggestions.isEmpty == true)
        #expect(model.transcripts[id]?.dismissed.isEmpty == true)
        undo.undo()
        #expect(Suggestions.list(model.transcripts[id]!).count == 1)
    }
}
