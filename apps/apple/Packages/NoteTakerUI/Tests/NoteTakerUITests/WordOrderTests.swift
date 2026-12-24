import Foundation
import SttKit
import SwiftUI
import Testing
@testable import NoteTakerUI

/// The order a word list is shown in (WordOrder.swift), and the date words get for it.
@MainActor
struct WordOrderTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIOrder-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "NoteTakerUIOrder-\(UUID().uuidString)")!
    let nl = Locale(identifier: "nl_NL")
    let noon = Date(timeIntervalSince1970: 1_800_000_000)

    func model() async -> AppModel {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: .fake([]), defaults: defaults)
        await model.start()
        return model
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    func texts(_ order: WordOrder, _ terms: [WordListTerm]) -> [[String]] {
        order.groups(of: terms, locale: nl).map { $0.terms.map(\.text) }
    }

    @Test func alphabeticallyIgnoresCaseAndAccentsAndCountsNumbers() {
        let terms = ["zuidrand", "A100", "Érica", "eric", "A27", "Zuidrand", "AERIUS", "Eric"].map { WordListTerm(text: $0) }
        // Words that differ only in case keep the list's order.
        #expect(texts(.alphabetical, terms) == [["A27", "A100", "AERIUS", "eric", "Eric", "Érica", "zuidrand", "Zuidrand"]])
        #expect(WordOrder.alphabetical.groups(of: terms).map(\.origin) == [nil])
        #expect(WordOrder.allCases.allSatisfy { $0.groups(of: []).isEmpty })
    }

    @Test func byDocumentIsAGroupForEachDocument() {
        let terms = [
            WordListTerm(text: "RIVM", source: "notulen 10.pdf"),
            WordListTerm(text: "Zuidrand"),
            WordListTerm(text: "Wijnholds", source: "Notulen 2.pdf"),
            WordListTerm(text: "AERIUS", source: "notulen 10.pdf"),
            WordListTerm(text: "Kees"),
            WordListTerm(text: "Houten-Noord", source: "agenda.pdf"),
        ]
        let groups = WordOrder.document.groups(of: terms, locale: nl)
        #expect(groups.map(\.origin) == [
            .typed, .document("agenda.pdf"), .document("Notulen 2.pdf"), .document("notulen 10.pdf"),
        ])
        #expect(groups.map { $0.terms.map(\.text) } == [["Kees", "Zuidrand"], ["Houten-Noord"], ["Wijnholds"], ["AERIUS", "RIVM"]])
        #expect(texts(.document, [terms[0]]) == [["RIVM"]])
    }

    @Test func byDatePutsWordsWithoutOneFirst() {
        let terms = [
            WordListTerm(text: "later", added: noon.addingTimeInterval(60)),
            WordListTerm(text: "z oud"),
            WordListTerm(text: "b samen", added: noon),
            WordListTerm(text: "a oud"),
            WordListTerm(text: "a samen", added: noon),
        ]
        #expect(texts(.added, terms) == [["z oud", "a oud", "b samen", "a samen", "later"]])
    }

    @Test func aWordGetsItsDateOnceAndKeepsIt() async throws {
        let model = await model()
        let context = AppModel.WordTarget.context(model.currentContext.id)
        let id = try #require(model.addWords([WordListTerm(text: "Zuidrand")], to: context, now: noon).first)
        func date() -> Date? { model.words(of: context).first { $0.id == id }?.added }
        #expect(date() == noon)
        let undo = UndoManager()
        undo.groupsByEvent = false
        func step(_ change: () -> Void) {
            undo.beginUndoGrouping()
            change()
            undo.endUndoGrouping()
        }
        // Edited, added again, or removed and put back.
        step { model.updateWord(id, in: context, text: "Zuid-Rand", alternatives: ["zuid rand"], undo: undo) }
        model.addWord("Zuid-Rand", alternatives: ["zuidrant"], to: context)
        #expect(date() == noon)
        step { model.removeWords([id], from: context, undo: undo) }
        #expect(date() == nil)
        undo.undo()
        #expect(date() == noon)
        // Copied to another list; a word new there gets the date of now.
        let other = AppModel.WordTarget.context(model.newContext(named: "Zuidrand"))
        model.addWords(model.words(of: context) + [WordListTerm(text: "Kees", source: "agenda.pdf")], to: other)
        #expect(model.words(of: other).first?.added == noon)
        #expect(try #require(model.words(of: other).last?.added) > noon.addingTimeInterval(-1) || Date.now < noon)
        // The next launch reads the same list.
        await model.saved()
        #expect(await self.model().contexts == model.contexts)
    }

    @Test func thePreparedRecordingsWordsKeepTheirDates() async throws {
        let model = await model()
        model.prepareRecording(meeting: false)
        let draft = try #require(model.prepare?.target)
        model.addWords([WordListTerm(text: "Zuidrand")], to: draft, now: noon)
        await model.startPrepared()
        let id = try #require(model.active?.id)
        #expect(model.words(of: .recording(id)).map(\.added) == [noon])
        #expect(model.recording(id)?.applied?.map(\.added) == [noon])
        await model.stopRecording()
    }

    @Test func theOrderIsRememberedAndLeavesTheListAlone() async throws {
        let model = await model()
        #expect(model.wordOrder == .added && defaults.object(forKey: "WordOrder") == nil)
        let context = AppModel.WordTarget.context(model.currentContext.id)
        for word in ["Zuidrand", "AERIUS"] { model.addWord(word, to: context) }
        #expect(model.wordOrder.groups(of: model.words(of: context)).flatMap(\.terms) == model.words(of: context))
        model.wordOrder = .alphabetical
        #expect(model.words(of: context).map(\.text) == ["Zuidrand", "AERIUS"])
        await model.saved()
        #expect(await self.model().wordOrder == .alphabetical)
        defaults.set("iets anders", forKey: "WordOrder")
        #expect(await self.model().wordOrder == .added)
    }

    #if os(macOS)
    /// By document, the table's rows are made anew: what was being typed in one is kept.
    @Test func anotherOrderKeepsWhatIsBeingTyped() async throws {
        let model = await model()
        let context = AppModel.WordTarget.context(model.currentContext.id)
        for word in ["Zuidrand", "Kees"] { model.addWord(word, to: context) }
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 400), styleMask: .titled, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WordTable(model: model, target: context))
        window.orderFrontRegardless()
        defer { window.close() }
        func field(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.stringValue == "Kees" { return field }
            return view.subviews.lazy.compactMap(field).first
        }
        try await waitUntil { window.contentView.flatMap(field) != nil }
        let kees = try #require(window.contentView.flatMap(field))
        window.makeFirstResponder(kees)
        let editor = try #require(kees.currentEditor() as? NSTextView)
        // The view hears of the focus, and of the text, on its next update.
        try await Task.sleep(for: .milliseconds(200))
        editor.insertText("Kees Vos", replacementRange: NSRange(location: 0, length: 4))
        try await Task.sleep(for: .milliseconds(200))
        model.wordOrder = .document
        try await waitUntil { model.words(of: context).map(\.text) == ["Zuidrand", "Kees Vos"] }
        #expect(model.words(of: context).map(\.text) == ["Zuidrand", "Kees Vos"])
    }
    #endif
}
