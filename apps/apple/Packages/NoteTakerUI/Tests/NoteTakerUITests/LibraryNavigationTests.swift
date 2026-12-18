import Foundation
import SttKit
import SwiftUI
import Testing
@testable import NoteTakerUI

/// The iPhone's library (ADR 0011, mockups-ios 1): its stack following the selection, its search,
/// a context named before it is made, and imports that leave the list where it is.
@MainActor
struct LibraryNavigationTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUINav-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "NoteTakerUINav-\(UUID().uuidString)")!

    var store: RecordingStore { RecordingStore(baseDirectory: base) }

    func model() async -> AppModel {
        let model = AppModel(store: store, models: .fake, input: .fake([]), defaults: defaults)
        await model.start()
        return model
    }

    // MARK: The stack's path

    let zuidrand = UUID(), algemeen = UUID()
    let stuurgroep = UUID(), interview = UUID(), term = UUID()

    /// Zuidrand with two recordings, Algemeen with none; `moved` puts Stuurgroep in Algemeen.
    func library(moved: Bool = false, without gone: Set<UUID> = []) -> LibraryRoute.Library {
        var contextOf = [stuurgroep: moved ? algemeen : zuidrand, interview: zuidrand]
        for id in gone { contextOf[id] = nil }
        let contexts = Set([zuidrand, algemeen]).subtracting(gone)
        return LibraryRoute.Library(contextOf: { contextOf[$0] }, isContext: { contexts.contains($0) })
    }

    @Test func aSelectionOpensItsPage() {
        let library = library()
        #expect(LibraryRoute.path(for: nil, from: [], in: library) == [])
        #expect(LibraryRoute.path(for: zuidrand, from: [], in: library) == [.context(zuidrand)])
        // A recording selected elsewhere (a new one, the Live Activity's link) opens on its
        // context's page, from wherever the stack was.
        #expect(LibraryRoute.path(for: stuurgroep, from: [], in: library) == [.context(zuidrand), .recording(stuurgroep)])
        #expect(LibraryRoute.path(for: stuurgroep, from: [.context(algemeen)], in: library)
            == [.context(zuidrand), .recording(stuurgroep)])
        #expect(LibraryRoute.path(for: algemeen, from: [.context(zuidrand), .recording(stuurgroep)], in: library)
            == [.context(algemeen)])
        // An id that is neither leaves the path.
        #expect(LibraryRoute.path(for: UUID(), from: [.context(zuidrand)], in: library) == [.context(zuidrand)])
    }

    @Test func aPathThatShowsTheSelectionStays() {
        let library = library()
        let paths: [[LibraryRoute]] = [
            [],
            [.context(zuidrand)],
            [.context(zuidrand), .recording(stuurgroep)],
            // The word list and a word keep their context selected.
            [.context(zuidrand), .wordList(zuidrand)],
            [.context(zuidrand), .wordList(zuidrand), .word(context: zuidrand, term: term)],
            // A recording opened from the search results: back goes to the results.
            [.recording(interview)],
        ]
        for path in paths {
            let selection = LibraryRoute.selection(of: path)
            #expect(LibraryRoute.path(for: selection, from: path, in: library) == path)
        }
        #expect(LibraryRoute.selection(of: []) == nil)
        #expect(LibraryRoute.selection(of: [.context(zuidrand), .wordList(zuidrand)]) == zuidrand)
        #expect(LibraryRoute.selection(of: [.context(zuidrand), .recording(stuurgroep)]) == stuurgroep)
    }

    @Test func thePathFollowsAMovedRecording() {
        let path: [LibraryRoute] = [.context(zuidrand), .recording(stuurgroep)]
        #expect(LibraryRoute.path(for: stuurgroep, from: path, in: library(moved: true))
            == [.context(algemeen), .recording(stuurgroep)])
        // Opened from the search, it stays where it is.
        #expect(LibraryRoute.path(for: stuurgroep, from: [.recording(stuurgroep)], in: library(moved: true))
            == [.recording(stuurgroep)])
    }

    @Test func whatIsDeletedLeavesThePath() {
        // A recording deleted on its page: back to its context's.
        #expect(LibraryRoute.path(
            for: nil, from: [.context(zuidrand), .recording(stuurgroep)], in: library(without: [stuurgroep]))
            == [.context(zuidrand)])
        #expect(LibraryRoute.path(for: nil, from: [.recording(stuurgroep)], in: library(without: [stuurgroep])) == [])
        // A context deleted: to the root, also from its word list.
        #expect(LibraryRoute.path(
            for: nil, from: [.context(zuidrand), .wordList(zuidrand)], in: library(without: [zuidrand, stuurgroep, interview]))
            == [])
        // Nothing selected, all still there: the root.
        #expect(LibraryRoute.path(for: nil, from: [.context(zuidrand)], in: library()) == [])
    }

    @Test func theModelsSelectionOpensItsPage() async throws {
        let model = await model()
        let zuidrand = model.newContext(named: "Zuidrand")
        let r = try await model.store.addRecording(title: "Stuurgroep", context: zuidrand)
        model.recordings = [r]
        model.selection = r.id
        #expect(LibraryRoute.path(for: model.selection, from: [], in: .init(model)) == [.context(zuidrand), .recording(r.id)])
        model.moveRecording(r.id, to: model.contexts[0].id)
        #expect(LibraryRoute.path(for: model.selection, from: [.context(zuidrand), .recording(r.id)], in: .init(model))
            == [.context(model.contexts[0].id), .recording(r.id)])
    }

    // MARK: Layout

    #if os(iOS)
    @Test func aCompactWidthIsTheStack() {
        #expect(LibraryLayout(.compact) == .stack)
        #expect(LibraryLayout(.regular) == .split)
        #expect(LibraryLayout(nil) == .split)
    }
    #endif

    // MARK: Search

    @Test func theSearchFindsContextsAndRecordings() async throws {
        let model = await model()
        let general = model.contexts[0].id
        let zuidrand = model.newContext(named: "Zuidrand")
        model.addWord("Rijkswaterstaat", to: .context(zuidrand))
        let jan = try await model.store.addRecording(title: "Stuurgroep 12 jan", context: zuidrand)
        let interview = try await model.store.addRecording(title: "Interview wethouder", context: zuidrand)
        let voorbereiding = try await model.store.addRecording(title: "Voorbereiding stuurgroep", context: general)
        model.recordings = [jan, interview, voorbereiding]

        let all = LibrarySearch(model: model, text: "  ")
        #expect(all.query.isEmpty && all.contexts == model.sidebarContexts)
        #expect(all.visible(in: try #require(model.context(zuidrand))).count == 2)

        // A recording's name, in every context.
        let byName = LibrarySearch(model: model, text: "stuurgroep")
        #expect(byName.contexts.map(\.id) == model.sidebarContexts.map(\.id))
        #expect(byName.visible(in: try #require(model.context(zuidrand))).map(\.id) == [jan.id])
        #expect(byName.visible(in: try #require(model.context(general))).map(\.id) == [voorbereiding.id])

        // A context's word: the context with all its recordings.
        let byWord = LibrarySearch(model: model, text: "rijkswater")
        #expect(byWord.contexts.map(\.id) == [zuidrand])
        #expect(byWord.visible(in: try #require(model.context(zuidrand))).count == 2)

        #expect(LibrarySearch(model: model, text: "nergens").contexts.isEmpty)
    }

    // MARK: The model

    @Test func aNewContextCanBeNamedFirst() async throws {
        let model = await model()
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let id = model.newContext(named: "  Klant Brinkhorst ", undo: undo)
        undo.endUndoGrouping()
        #expect(model.context(id)?.name == "Klant Brinkhorst")
        #expect(model.selection == id)
        undo.undo()
        #expect(model.context(id) == nil)
        // An empty name: the usual one.
        let unnamed = model.newContext(named: " ", select: false)
        let name = try #require(model.context(unnamed)?.name)
        #expect(name == "Nieuwe context" || name == "New Context")
        #expect(model.selection == nil)
    }

    @Test func anImportCanLeaveTheSelection() async throws {
        let model = await model()
        let zuidrand = model.newContext(named: "Zuidrand")
        model.selectsNewImports = false
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("Overleg.wav")
        try writeWav([Float](repeating: 0, count: 16_000), to: url)
        let id = try #require(await model.importFiles([url]).first)
        // Into the context shown, which stays shown; the row has its progress.
        #expect(model.recording(id)?.contextId == zuidrand)
        #expect(model.selection == zuidrand)
        model.selectsNewImports = true
        let shown = try #require(await model.importFiles([url]).first)
        #expect(model.selection == shown)
        await model.delete(id)
        await model.delete(shown)
    }

    /// iOS deletes for good; the Mac puts it in the Trash (one text, by device).
    @Test func deletingSaysWhereItGoes() {
        let recording = String(localized: "De opname en het verslag gaan naar de prullenmand.", bundle: .module)
        let context = String(localized: "De \(3) opnames in deze context gaan naar de prullenmand.", bundle: .module)
        let one = String(localized: "De \(1) opnames in deze context gaan naar de prullenmand.", bundle: .module)
        #expect(context.contains("3") && !one.contains("1"))
        for text in [recording, context, one] {
            #if os(macOS)
            #expect(text.contains("prullenmand") || text.contains("Trash"))
            #else
            #expect(text.contains("verwijderd") || text.contains("deleted"))
            #endif
        }
    }

    @Test func aRowSaysHowFarItIs() {
        #expect(RecordingRow.subtitle("Wordt afgerond", progress: nil) == "Wordt afgerond")
        let text = RecordingRow.subtitle("Wordt uitgeschreven", progress: 0.4)
        #expect(text.hasPrefix("Wordt uitgeschreven · ") && text.contains("40"))
    }
}
