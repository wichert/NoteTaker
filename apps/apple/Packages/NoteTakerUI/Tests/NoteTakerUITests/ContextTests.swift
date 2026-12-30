import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Contexts in the app (Contexts.swift, ADR 0010): where new recordings go, their words and
/// language, editing, deleting and moving.
@MainActor
struct ContextTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUICtx-\(UUID().uuidString)")
    let speech = syntheticAudio(seconds: 10, seed: 3)
    let defaults = UserDefaults(suiteName: "NoteTakerUICtx-\(UUID().uuidString)")!

    var store: RecordingStore { RecordingStore(baseDirectory: base) }

    func model(_ input: AudioInput = .fake([])) async -> AppModel {
        let model = AppModel(store: store, models: .fake, input: input, defaults: defaults)
        await model.start()
        return model
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    /// An undo manager outside an event loop: each `step` is its own undo step.
    func undoManager() -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return undo
    }

    func step(_ undo: UndoManager, _ change: () async -> Void) async {
        undo.beginUndoGrouping()
        await change()
        undo.endUndoGrouping()
    }

    /// Two seconds of 16 kHz audio as a WAV file to import.
    func wav(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(name)
        try writeWav(Array(speech.prefix(32_000)), to: url)
        return url
    }

    func stored(_ id: UUID) async -> Recording? { await store.all().first { $0.id == id } }

    func isAlgemeen(_ name: String) -> Bool { name == "Algemeen" || name == "General" }

    /// Records until 5 s are in, then stops.
    func record(_ model: AppModel, in context: UUID? = nil) async throws -> UUID {
        let id = try #require(await model.startRecording(context: context))
        try await waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        await model.stopRecording()
        return id
    }

    @Test func aNewLibraryHasAlgemeen() async throws {
        let model = await model()
        #expect(model.contexts.count == 1)
        let algemeen = try #require(model.contexts.first)
        #expect(isAlgemeen(algemeen.name) && algemeen.language == .nl && algemeen.terms.isEmpty)
        #expect(model.currentContext == algemeen && model.sidebarContexts == [algemeen])
        #expect(model.saveError == nil)
        // Saved: the next launch has the same one.
        await model.saved()
        #expect(await self.model().contexts == [algemeen])
    }

    @Test func oldWordListsBecomeContexts() async throws {
        let lists = [
            WordList(title: "Project Alfa", terms: [WordListTerm(text: "FluidAudio", alternatives: ["fluid audio"])]),
            WordList(title: "Oud project", terms: [WordListTerm(text: "Notulist")], inUse: false),
        ]
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try JSONEncoder().encode(lists).write(to: base.appendingPathComponent("word-lists.json"))
        let old = try await store.addRecording(title: "Overleg", applied: lists[0].terms)
        #expect(old.contextId == nil)

        let model = await model()
        #expect(model.contexts.count == 2)
        #expect(isAlgemeen(model.contexts[0].name) && model.contexts[0].terms.map(\.text) == ["FluidAudio"])
        #expect(model.contexts[1].id == lists[1].id && model.contexts[1].name == "Oud project")
        #expect(model.contexts[1].terms.map(\.text) == ["Notulist"])
        // The recording is in Algemeen, and says so on disk.
        #expect(model.recording(old.id)?.contextId == model.contexts[0].id)
        #expect(await stored(old.id)?.contextId == model.contexts[0].id)
        #expect(model.recordings(in: model.contexts[0].id).map(\.id) == [old.id])
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("word-lists.json").path))
    }

    @Test func newRecordingsAndImportsGoIntoTheCurrentContext() async throws {
        let model = await model(.fake(speech))
        let algemeen = model.contexts[0].id
        let zuidrand = model.newContext()
        // The context chosen in the sidebar.
        #expect(model.selection == zuidrand && model.currentContext.id == zuidrand)
        let recorded = try await record(model)
        #expect(model.recording(recorded)?.contextId == zuidrand)

        // A recording chosen in another context: that recording's context.
        model.selection = algemeen
        let first = try #require(await model.importFiles([try wav("Eerste.wav")]).first)
        #expect(model.recording(first)?.contextId == algemeen)
        model.selection = recorded
        let second = try #require(await model.importFiles([try wav("Tweede.wav")]).first)
        #expect(model.recording(second)?.contextId == zuidrand)

        // Nothing chosen: the context used last.
        model.selection = algemeen
        let third = try #require(await model.importFiles([try wav("Derde.wav")]).first)
        model.selection = nil
        #expect(model.currentContext.id == algemeen)
        let fourth = try #require(await model.importFiles([try wav("Vierde.wav")]).first)
        #expect(model.recording(third)?.contextId == algemeen && model.recording(fourth)?.contextId == algemeen)
        // Also after a relaunch (once the imports are done, so only one copy works on them).
        model.selection = nil
        _ = try await record(model, in: zuidrand)
        try await waitUntil { model.recordings.allSatisfy { $0.state == .ready } }
        let reloaded = await self.model()
        reloaded.selection = nil
        #expect(reloaded.currentContext.id == zuidrand)
    }

    @Test func aRecordingGetsItsContextsWordsAndLanguage() async throws {
        let model = await model(.fake(speech))
        let id = model.newContext(select: false)
        model.setLanguage(.en, of: id)
        model.addWord("Zuidrand", alternatives: ["zuid rand"], to: .context(id))
        model.addWord("Brinkhorst", to: .context(id))
        let own = [WordListTerm(text: "Brinkhorst", alternatives: ["brink horst"]), WordListTerm(text: "AERIUS")]

        let imported = try #require(await model.importFiles([try wav("Overleg.wav")], context: id, words: own).first)
        let r = try #require(model.recording(imported))
        #expect(r.language == .en && r.contextId == id)
        #expect(r.words?.map(\.text) == ["Brinkhorst", "AERIUS"])
        // Its own words first, then the context's; each once.
        #expect(r.applied?.map(\.text) == ["Brinkhorst", "AERIUS", "Zuidrand"])
        #expect(r.applied?.first?.alternatives == ["brink horst"])
        #expect(r.applied == model.merged(for: r))
        #expect(await stored(imported)?.applied == r.applied)

        let recorded = try await record(model, in: id)
        #expect(model.recording(recorded)?.language == .en)
        #expect(model.recording(recorded)?.applied?.map(\.text) == ["Zuidrand", "Brinkhorst"])

        // The language is for new recordings: these keep theirs.
        model.setLanguage(.nl, of: id)
        try await waitUntil { model.recording(imported)?.state == .ready }
        await model.saved()
        #expect(model.recording(imported)?.language == .en && model.recording(recorded)?.language == .en)
        #expect(await stored(imported)?.language == .en)
        let dutch = try await record(model, in: id)
        #expect(model.recording(dutch)?.language == nil && model.recording(dutch)?.spokenLanguage == .nl)
    }

    @Test func contextsAreEditedSavedAndUndone() async throws {
        let model = await model()
        let undo = undoManager()
        var id = UUID()
        await step(undo) { id = model.newContext(undo: undo) }
        #expect(model.selection == id)
        let created = try #require(model.context(id)?.name)
        #expect(created == "Nieuwe context" || created == "New Context")
        await step(undo) { model.renameContext(id, to: "  Zuidrand ", undo: undo) }
        await step(undo) { model.renameContext(id, to: "   ", undo: undo) } // an empty name is not taken
        await step(undo) {
            model.addWord(" FluidAudio ", alternatives: AppModel.alternatives(from: "fluid audio, "), to: .context(id), undo: undo)
        }
        await step(undo) { model.addWord("Simplon", to: .context(id), undo: undo) }
        // The same word again: its alternatives are added, it is not listed twice.
        await step(undo) {
            model.addWord("FluidAudio", alternatives: ["Fluid Audio", "fluid audio"], to: .context(id), undo: undo)
        }
        var context = try #require(model.context(id))
        #expect(context.name == "Zuidrand")
        #expect(context.terms.map(\.text) == ["FluidAudio", "Simplon"])
        #expect(context.terms[0].alternatives == ["fluid audio", "Fluid Audio"])

        let simplon = context.terms[1].id
        await step(undo) { model.updateWord(simplon, in: .context(id), text: "Simplon", alternatives: ["simpel on"], undo: undo) }
        #expect(model.words(of: .context(id))[1].alternatives == ["simpel on"])
        await step(undo) { model.removeWords([simplon], from: .context(id), undo: undo) }
        #expect(model.words(of: .context(id)).map(\.text) == ["FluidAudio"])
        #expect(["Woord verwijderen", "Delete Word"].contains(undo.undoActionName))
        undo.undo()
        #expect(model.words(of: .context(id)).map(\.text) == ["FluidAudio", "Simplon"])

        await step(undo) { model.setLanguage(.en, of: id, undo: undo) }
        #expect(model.context(id)?.language == .en)
        #expect(["Taal wijzigen", "Change Language"].contains(undo.undoActionName))
        undo.undo()
        #expect(model.context(id)?.language == .nl)
        undo.redo()
        #expect(model.context(id)?.language == .en)

        // Saved, so it is there after a relaunch.
        await model.saved()
        context = try #require(model.context(id))
        let reloaded = await self.model()
        #expect(reloaded.contexts == model.contexts && reloaded.context(id) == context)

        // A new context is undone by removing it, while nothing is recorded in it.
        var other = UUID()
        await step(undo) { other = model.newContext(undo: undo) }
        #expect(model.contexts.count == 3 && model.selection == other)
        undo.undo()
        #expect(model.context(other) == nil && model.selection == nil)
        undo.redo()
        #expect(model.context(other) != nil)
        await model.saved()
        #expect(await self.model().contexts.count == 3)
    }

    @Test func undoKeepsWordsAddedMeanwhileWithoutAnUndoStep() async throws {
        let model = await model()
        let id = model.newContext(select: false)
        let undo = undoManager()
        await step(undo) { model.addWord("Jansen", to: .context(id), undo: undo) }
        await step(undo) { model.renameContext(id, to: "Zuidrand", undo: undo) }
        // A document's words come in later, with no undo step.
        model.addWords([WordListTerm(text: "Rijkswaterstaat", source: "agenda.pdf")], to: .context(id))
        undo.undo()
        #expect(model.context(id)?.name == "Nieuwe context" || model.context(id)?.name == "New Context")
        #expect(model.words(of: .context(id)).map(\.text) == ["Jansen", "Rijkswaterstaat"])
        undo.undo()
        #expect(model.words(of: .context(id)).map(\.text) == ["Rijkswaterstaat"])
        undo.redo()
        #expect(model.words(of: .context(id)).map(\.text) == ["Jansen", "Rijkswaterstaat"])
        await model.saved()
        #expect(await self.model().context(id)?.terms.map(\.text) == ["Jansen", "Rijkswaterstaat"])

        // A recording's own words, the same.
        let recorder = await self.model(.fake(speech))
        let r = try await record(recorder)
        await step(undo) { recorder.addWord("Wijnholds", to: .recording(r), undo: undo) }
        recorder.addWords([WordListTerm(text: "Schonauwen", source: "agenda.pdf")], to: .recording(r))
        undo.undo()
        #expect(recorder.words(of: .recording(r)).map(\.text) == ["Schonauwen"])
    }

    @Test func aNewContextFilledFromADocumentIsNotUndone() async throws {
        let model = await model()
        let undo = undoManager()
        var id = UUID()
        await step(undo) { id = model.newContext(undo: undo) }
        model.addWords([WordListTerm(text: "Rijkswaterstaat", source: "agenda.pdf")], to: .context(id))
        undo.undo()
        #expect(model.context(id)?.terms.map(\.text) == ["Rijkswaterstaat"])
    }

    @Test func aRecordingsOwnWordsAreEditedAndUndone() async throws {
        let model = await model(.fake(speech))
        let id = try await record(model)
        let undo = undoManager()
        await step(undo) { model.addWord("Wijnholds", alternatives: ["wijn holds"], to: .recording(id), undo: undo) }
        #expect(model.recording(id)?.words?.map(\.text) == ["Wijnholds"])
        #expect(model.merged(for: try #require(model.recording(id))).map(\.text) == ["Wijnholds"])
        await model.saved()
        #expect(await stored(id)?.words == model.recording(id)?.words)
        await step(undo) { model.removeWords(Set(model.words(of: .recording(id)).map(\.id)), from: .recording(id), undo: undo) }
        // An empty list is left out of recording.json.
        #expect(model.recording(id)?.words == nil)
        await model.saved()
        let json = try String(contentsOf: model.store.folder(for: id).appendingPathComponent("recording.json"), encoding: .utf8)
        #expect(!json.contains(#""words""#))
        undo.undo()
        #expect(model.recording(id)?.words?.map(\.text) == ["Wijnholds"])
        undo.undo()
        #expect(model.recording(id)?.words == nil)
        await model.saved()
        #expect(await stored(id)?.words == nil)
    }

    @Test func manyWordsAreAddedInOneSave() async throws {
        let model = await model()
        let id = model.contexts[0].id
        let terms = (1...50).map { WordListTerm(text: "Woord\($0)", source: "agenda.pdf") }
        let undo = undoManager()
        var ids: [UUID] = []
        await step(undo) { ids = model.addWords(terms + [WordListTerm(text: "Woord1", alternatives: ["woord een"])], to: .context(id), undo: undo) }
        #expect(model.context(id)?.terms.count == 50)
        #expect(ids.count == 51 && ids[50] == ids[0])
        #expect(model.context(id)?.terms.first?.alternatives == ["woord een"])
        #expect(model.context(id)?.terms.first?.source == "agenda.pdf")
        // One step: each save registers its own way back, so one undo takes them all away.
        undo.undo()
        #expect(model.context(id)?.terms.isEmpty == true)
        #expect(!undo.canUndo)
        undo.redo()
        await model.saved()
        #expect(await self.model().context(id)?.terms.count == 50)
        // A word copied from another list, with an id this list already has, gets an id of its own.
        let copied = WordListTerm(id: try #require(model.context(id)?.terms.first?.id), text: "Ander")
        let added = model.addWords([copied], to: .context(id))
        #expect(added.count == 1 && added[0] != copied.id)
        #expect(Set(model.context(id)?.terms.map(\.id) ?? []).count == 51)
    }

    @Test func deletingAContextTrashesItsRecordings() async throws {
        let model = await model(.fake(syntheticAudio(seconds: 30, seed: 3), speed: 20))
        let undo = undoManager()
        let algemeen = model.contexts[0].id
        var zuidrand = UUID()
        await step(undo) { zuidrand = model.newContext(undo: undo) }
        await step(undo) { model.renameContext(zuidrand, to: "Zuidrand", undo: undo) }

        // Not while something is recorded in it.
        let recording = try #require(await model.startRecording(context: zuidrand))
        #expect(!model.canDeleteContext(zuidrand) && model.canDeleteContext(algemeen))
        await model.deleteContext(zuidrand)
        #expect(model.context(zuidrand) != nil && model.recording(recording) != nil)
        await model.stopRecording()
        #expect(model.canDeleteContext(zuidrand))

        // An import in it is stopped; its recordings go, and the others stay.
        let kept = try #require(await model.importFiles([try wav("Blijft.wav")], context: algemeen).first)
        let importing = try #require(await model.importFiles([try wav("Weg.wav")], context: zuidrand).first)
        #expect(model.recording(importing)?.state == .importing)
        await model.deleteContext(zuidrand)
        #expect(model.context(zuidrand) == nil && model.selection != zuidrand)
        #expect(model.recording(recording) == nil && model.recording(importing) == nil && !model.queue.contains(importing))
        #expect(await store.all().map(\.id) == [kept])
        // Not undoable: the steps before it leave it gone.
        undo.undo()
        undo.undo()
        #expect(model.context(zuidrand) == nil)

        // The last one leaves an empty Algemeen.
        try await waitUntil { model.recording(kept)?.state == .ready }
        await model.deleteContext(algemeen)
        #expect(model.contexts.count == 1 && model.recordings.isEmpty)
        #expect(model.contexts[0].id != algemeen && isAlgemeen(model.contexts[0].name) && model.contexts[0].terms.isEmpty)
        await model.saved()
        #expect(await self.model().contexts == model.contexts)
    }

    @Test func aMoveDuringARecordingIsKeptAfterStop() async throws {
        let model = await model(.fake(syntheticAudio(seconds: 30, seed: 3), speed: 20))
        let other = model.newContext(select: false)
        let id = try #require(await model.startRecording())
        #expect(model.recording(id)?.contextId == model.contexts[0].id)
        let undo = undoManager()
        await step(undo) { model.moveRecording(id, to: other, undo: undo) }
        #expect(model.recording(id)?.contextId == other)
        #expect(["Naar een andere context", "Move to Another Context"].contains(undo.undoActionName))
        try await waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        await model.stopRecording()
        #expect(model.recording(id)?.state == .ready)
        #expect(model.recording(id)?.contextId == other)
        await model.saved()
        #expect(await stored(id)?.contextId == other)
        #expect(model.recordings(in: other).map(\.id) == [id])

        undo.undo()
        #expect(model.recording(id)?.contextId == model.contexts[0].id)
        await model.saved()
        #expect(await stored(id)?.contextId == model.contexts[0].id)
    }

    @Test func aMoveIsNotUndoneIntoADeletedContext() async throws {
        var model = await model()
        let from = model.newContext(select: false)
        let to = model.newContext(select: false)
        await model.saved()
        let r = try await store.addRecording(title: "Overleg", context: from)
        model = await self.model()
        let undo = undoManager()
        await step(undo) { model.moveRecording(r.id, to: to, undo: undo) }
        await model.deleteContext(from)
        #expect(model.context(from) == nil && model.recording(r.id) != nil)
        undo.undo()
        #expect(model.recording(r.id)?.contextId == to)
        await model.saved()
        #expect(await stored(r.id)?.contextId == to)
        // Nor into a context that isn't there.
        model.moveRecording(r.id, to: UUID())
        #expect(model.recording(r.id)?.contextId == to)
    }

    @Test func theSidebarListsContextsByTheirNewestRecording() async throws {
        var model = await model()
        let algemeen = model.contexts[0].id
        let bravo = model.newContext(select: false)
        model.renameContext(bravo, to: "Bravo")
        let alfa = model.newContext(select: false)
        model.renameContext(alfa, to: "alfa")
        let zulu = model.newContext(select: false)
        model.renameContext(zulu, to: "Zulu")
        await model.saved()
        let day: TimeInterval = 86_400
        _ = try await store.addRecording(title: "Oud", context: algemeen, now: .now - 3 * day)
        _ = try await store.addRecording(title: "Ouder", context: zulu, now: .now - 5 * day)
        _ = try await store.addRecording(title: "Nieuw", context: zulu, now: .now - day)
        model = await self.model()
        // With recordings first, newest on top; then the others by name.
        #expect(model.sidebarContexts.map(\.id) == [zulu, algemeen, alfa, bravo])
        #expect(model.recordings(in: zulu).map(\.title) == ["Nieuw", "Ouder"])
        // The stored order still decides where a recording without a known context goes.
        #expect(model.contexts.map(\.id) == [algemeen, bravo, alfa, zulu])
    }

    @Test func ownWordsChangedDuringAnImportAreKept() async throws {
        let model = await model()
        let id = try #require(await model.importFiles([try wav("Overleg.wav")], words: [WordListTerm(text: "Simplon")]).first)
        #expect(model.recording(id)?.state == .importing)
        model.addWord("Wijnholds", to: .recording(id))
        try await waitUntil { model.recording(id)?.state == .ready }
        #expect(model.recording(id)?.words?.map(\.text) == ["Simplon", "Wijnholds"])
        await model.saved()
        #expect(await stored(id)?.words?.map(\.text) == ["Simplon", "Wijnholds"])
        #expect(await stored(id)?.state == .ready)
    }

    @Test func anUnknownContextIdIsLeftOnDisk() async throws {
        let gone = UUID()
        let unknown = try await store.addRecording(title: "Elders", context: gone)
        let plain = try await store.addRecording(title: "Zonder")
        let model = await model()
        let first = model.contexts[0].id
        #expect(Set(model.recordings(in: first).map(\.id)) == [unknown.id, plain.id])
        #expect(model.context(of: try #require(model.recording(unknown.id))).id == first)
        #expect(await stored(unknown.id)?.contextId == gone)
        #expect(await stored(plain.id)?.contextId == first)
        #expect(model.recording(plain.id)?.contextId == first)
    }

    @Test func migratedWordsAreKeptWhenContextsCannotBeSaved() async throws {
        let lists = [
            WordList(title: "Project Alfa", terms: [WordListTerm(text: "FluidAudio")]),
            WordList(title: "Oud project", terms: [WordListTerm(text: "Notulist")], inUse: false),
        ]
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let wordLists = base.appendingPathComponent("word-lists.json")
        try JSONEncoder().encode(lists).write(to: wordLists)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path) }

        let model = await model()
        #expect(model.saveError != nil)
        #expect(model.contexts.count == 2 && model.contexts[0].terms.map(\.text) == ["FluidAudio"])
        #expect(model.contexts[1].name == "Oud project")
        #expect(FileManager.default.fileExists(atPath: wordLists.path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("contexts.json").path))

        // Once the folder can be written to, the next change saves them.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
        model.saveError = nil
        model.renameContext(model.contexts[1].id, to: "Project Beta")
        await model.saved()
        #expect(model.saveError == nil)
        #expect(try await store.contexts(defaultName: "Algemeen").map(\.name) == [model.contexts[0].name, "Project Beta"])
    }

    @Test func aContextsFileThatCannotBeReadIsNeverSavedOver() async throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let file = base.appendingPathComponent("contexts.json")
        try Data(#"{"contexts": [{ niet af"#.utf8).write(to: file)
        // It cannot be kept aside either.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path) }

        let model = await model()
        #expect(model.saveError != nil && model.contexts.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
        model.saveError = nil
        model.addWord("Kees", to: .context(model.contexts[0].id))
        await model.saved()
        #expect(model.saveError != nil)
        #expect(try Data(contentsOf: file) == Data(#"{"contexts": [{ niet af"#.utf8))
    }
}

/// A mono 16 kHz WAV file of `samples`.
func writeWav(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8)); put(36 + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
    put(UInt32(16_000)); put(UInt32(32_000)); put(UInt16(2)); put(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); put(bytes)
    for s in samples { put(Int16(max(-1, min(1, s)) * 32_767)) }
    try data.write(to: url)
}
