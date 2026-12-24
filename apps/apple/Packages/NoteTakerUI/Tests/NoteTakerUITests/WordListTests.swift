import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// The word list in a compact width (mockups-ios 6a, 6b): what a row says under the word, and
/// what the word's own screen saves.
@MainActor
struct WordListTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIWords-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "NoteTakerUIWords-\(UUID().uuidString)")!

    func model() async -> AppModel {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: .fake([]), defaults: defaults)
        await model.start()
        return model
    }

    @Test func aRowSaysTheAlternativesElseTheDocumentElseNothing() {
        let said = WordListTerm(text: "AERIUS", alternatives: ["aerius", "a-rius"], source: "plan.pdf")
        #expect(WordDetail.of(said, showsOrigin: false) == .alternatives(["aerius", "a-rius"]))
        #expect(WordDetail.of(said, showsOrigin: true) == .alternatives(["aerius", "a-rius"]))
        let found = WordListTerm(text: "Houten-Noord", source: "projectplan.pdf")
        #expect(WordDetail.of(found, showsOrigin: false) == .source("projectplan.pdf"))
        let typed = WordListTerm(text: "Schonauwen")
        #expect(WordDetail.of(typed, showsOrigin: false) == WordDetail.none)
        // In the sheet (mockup 7): "zelf toegevoegd".
        #expect(WordDetail.of(typed, showsOrigin: true) == .own)
        // Under the document's title, only the alternatives.
        #expect(WordDetail.of(said, showsOrigin: true, grouped: true) == .alternatives(["aerius", "a-rius"]))
        #expect(WordDetail.of(found, showsOrigin: true, grouped: true) == WordDetail.none)
        #expect(WordDetail.of(typed, showsOrigin: true, grouped: true) == WordDetail.none)
    }

    @Test func anUnchangedWordIsNotSaved() {
        let term = WordListTerm(text: "AERIUS", alternatives: ["aerius", "a-rius"])
        #expect(WordEdit.change(of: term, text: "AERIUS", alternatives: "aerius, a-rius") == nil)
        // Spaces and how the alternatives are separated change nothing either.
        #expect(WordEdit.change(of: term, text: " AERIUS ", alternatives: "aerius;a-rius, aerius") == nil)
    }

    @Test func theScreenSavesTheTextAndTheAlternatives() {
        let term = WordListTerm(text: "Omgevingsplan Zuidrand", source: "projectplan.pdf")
        #expect(WordEdit.change(of: term, text: "Omgevingsplan Zuidrand", alternatives: "omgevingsplan zuid rand")
            == WordEdit(text: "Omgevingsplan Zuidrand", alternatives: ["omgevingsplan zuid rand"]))
        #expect(WordEdit.change(of: term, text: "Omgevingsplan Zuid ", alternatives: "")
            == WordEdit(text: "Omgevingsplan Zuid", alternatives: []))
        // The word itself is no other way of saying it.
        #expect(WordEdit.change(of: term, text: "Zuidrand", alternatives: "Zuidrand, zuid rand")
            == WordEdit(text: "Zuidrand", alternatives: ["zuid rand"]))
    }

    @Test func anEmptiedWordKeepsItsText() {
        let term = WordListTerm(text: "Rijkswaterstaat", alternatives: ["rijks waterstaat"])
        #expect(WordEdit.change(of: term, text: "  ", alternatives: "rijks waterstaat") == nil)
        #expect(WordEdit.change(of: term, text: "", alternatives: "")
            == WordEdit(text: "Rijkswaterstaat", alternatives: []))
    }

    @Test func savingAnEmptiedWordKeepsItOnTheList() async throws {
        let model = await model()
        let context = model.currentContext.id
        let id = try #require(model.addWord("Rijkswaterstaat", alternatives: ["rws"], to: .context(context)))
        let term = try #require(model.words(of: .context(context)).first)
        let edit = try #require(WordEdit.change(of: term, text: "", alternatives: "rws, rijks waterstaat"))
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        model.updateWord(id, in: .context(context), text: edit.text, alternatives: edit.alternatives, undo: undo)
        undo.endUndoGrouping()
        let saved = try #require(model.words(of: .context(context)).first)
        #expect(saved.id == id)
        #expect(saved.text == "Rijkswaterstaat")
        #expect(saved.alternatives == ["rws", "rijks waterstaat"])
        // One step back.
        #expect(undo.undoActionName == String(localized: "Woord wijzigen", bundle: .module))
        undo.undo()
        #expect(model.words(of: .context(context)).first?.alternatives == ["rws"])
    }
}
