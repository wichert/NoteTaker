import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

@MainActor
struct WordListTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIWords-\(UUID().uuidString)")
    let speech = syntheticAudio(seconds: 10, seed: 3)

    func model(_ input: AudioInput) async -> AppModel {
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, input: input)
        await model.start()
        return model
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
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

    @Test func wordListsAreEditedSavedAndUndone() async throws {
        let model = await self.model(.fake([]))
        let undo = undoManager()
        var id = UUID()
        await step(undo) { id = model.newWordList(undo: undo) }
        #expect(model.selection == id)
        #expect(model.wordList(id)?.inUse == true)
        await step(undo) { model.renameWordList(id, to: "  Project Alfa ", undo: undo) }
        await step(undo) { model.addWord(" FluidAudio ", alternatives: AppModel.alternatives(from: "fluid audio, "), to: id, undo: undo) }
        await step(undo) { model.addWord("Simplon", to: id, undo: undo) }
        // The same word again: its alternatives are added, it is not listed twice.
        await step(undo) { model.addWord("FluidAudio", alternatives: ["Fluid Audio", "fluid audio"], to: id, undo: undo) }
        var list = try #require(model.wordList(id))
        #expect(list.title == "Project Alfa")
        #expect(list.terms.map(\.text) == ["FluidAudio", "Simplon"])
        #expect(list.terms[0].alternatives == ["fluid audio", "Fluid Audio"])

        let simplon = list.terms[1].id
        await step(undo) { model.updateWord(simplon, in: id, text: "Simplon", alternatives: ["simpel on"], undo: undo) }
        #expect(model.wordList(id)?.terms[1].alternatives == ["simpel on"])
        await step(undo) { model.removeWords([simplon], from: id, undo: undo) }
        #expect(model.wordList(id)?.terms.map(\.text) == ["FluidAudio"])
        undo.undo()
        #expect(model.wordList(id)?.terms.map(\.text) == ["FluidAudio", "Simplon"])

        await step(undo) { model.setWordList(id, inUse: false, undo: undo) }
        #expect(model.wordListInUse.isEmpty)
        undo.undo()
        #expect(model.wordListInUse.map(\.text) == ["FluidAudio", "Simplon"])

        // Saved, so it is there after a relaunch.
        await model.saved()
        list = try #require(model.wordList(id))
        let reloaded = await self.model(.fake([]))
        #expect(reloaded.wordLists == [list])

        await step(undo) { model.deleteWordList(id, undo: undo) }
        #expect(model.wordLists.isEmpty && model.selection == nil)
        undo.undo()
        #expect(model.wordLists == [list])
    }

    @Test func newRecordingsAndImportsGetTheListsInUse() async throws {
        let model = await self.model(.fake(speech))
        let alfa = model.newWordList()
        model.addWord("FluidAudio", alternatives: ["fluid audio"], to: alfa)
        let off = model.newWordList()
        model.addWord("Simplon", to: off)
        model.setWordList(off, inUse: false)

        let imported = try #require(await model.importFiles([try wav("Overleg.wav")]).first)
        #expect(model.recording(imported)?.wordList?.map(\.text) == ["FluidAudio"])
        try await waitUntil { model.recording(imported)?.state == .ready }

        await model.startRecording()
        let recorded = try #require(model.active?.id)
        #expect(model.recording(recorded)?.wordList?.first?.alternatives == ["fluid audio"])
        try await waitUntil { (model.active?.status.duration ?? 0) >= 5 }
        await model.stopRecording()
        #expect(model.recording(recorded)?.state == .ready)

        // Without a list in use, a recording notes none.
        model.setWordList(alfa, inUse: false)
        let plain = try #require(await model.importFiles([try wav("Zonder.wav")]).first)
        #expect(model.recording(plain)?.wordList == nil)
    }
}

/// A mono 16 kHz WAV file of `samples`.
private func writeWav(_ samples: [Float], to url: URL) throws {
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
