import AVFoundation
import Foundation
import SttKit
import Testing
@testable import NoteTakerUI

/// Fixing words (Fixes.swift). The fake engine writes "woorden." over and over, one word per
/// sentence, so every other word is the same mistake.
@MainActor
struct FixTests {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("NoteTakerUIFix-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "NoteTakerUIFix-\(UUID().uuidString)")!

    func waitUntil(_ condition: () -> Bool) async throws {
        // Only for what never comes: on CI a short import can take a minute, next to all other tests.
        for _ in 0..<10_000 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
        #expect(condition())
    }

    /// 12 s of tone and silence as a 48 kHz WAV (written and closed before it is imported).
    func wav() throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("Overleg.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let n = AVAudioFrameCount(48_000 * 12)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buffer.frameLength = n
        for i in 0..<Int(n) {
            buffer.floatChannelData![0][i] = (i / 48_000) % 3 != 0 ? 0.3 * sin(Float(i) * 0.06) : 0
        }
        try file.write(from: buffer)
        return url
    }

    /// An imported recording.
    func imported() async throws -> (AppModel, UUID) {
        let url = try wav()
        let model = AppModel(store: RecordingStore(baseDirectory: base), models: .fake, defaults: defaults)
        await model.start()
        let id = try #require(await model.importFiles([url]).first)
        try await waitUntil { model.recording(id)?.state == .ready }
        return (model, id)
    }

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

    func words(_ model: AppModel, _ id: UUID) -> [Word] {
        model.transcripts[id]?.segments.flatMap(\.sentences).flatMap(\.words) ?? []
    }

    /// "woorden." at word 0 becomes "werden."; the selection was "woorden", without the full stop.
    let edit = Edit(first: 0, count: 1, text: "werden.", wrong: "woorden", right: "werden")

    @Test func aPlainEditIsSavedAndUndone() async throws {
        let (model, id) = try await imported()
        let before = try #require(await model.transcript(for: id))
        #expect(words(model, id).count >= 4)
        let undo = undoManager()
        await step(undo) {
            await model.applyFix(id, edit: Edit(first: 1, count: 1, text: "woorden,", wrong: ".", right: ","), undo: undo)
        }
        #expect(words(model, id)[1].text == "woorden,")
        #expect(words(model, id)[1].edited)
        await model.saved()
        let stored = try #require(try await model.store.transcript(for: id))
        #expect(stored == model.transcripts[id])
        undo.undo()
        #expect(model.transcripts[id] == before)
    }

    @Test func aFixEverywhereWritesOnlyTheCheckedPlaces() async throws {
        let (model, id) = try await imported()
        let search = try await model.searchFix(id, edit: edit)
        // Segments may end in "woord", which is not the same mistake.
        let same = words(model, id).indices.filter { words(model, id)[$0].text == "woorden." && $0 > 0 }
        #expect(search.proposals.map { Int($0.first) } == same)
        // So many of the same words are a common word: proposed, but not checked (ADR 0006).
        #expect(same.count > 10)
        #expect(search.proposals.allSatisfy { $0.same && !$0.checked && $0.oldText == "woorden." })
        let accepted = search.proposals.prefix(2).map(\.id)
        await model.applyFix(id, edit: edit, search: search, accepted: accepted)
        let texts = words(model, id).map(\.text)
        // Every word starts a sentence, so the fix is capitalized there.
        let fixed = [0] + same.prefix(2)
        #expect(fixed.map { texts[$0] } == ["werden.", "Werden.", "Werden."])
        #expect(texts.filter { $0 == "woorden." }.count == same.count - 2)
        #expect(words(model, id).indices.filter { words(model, id)[$0].edited } == fixed)

        // Fixed words are not found again.
        let next = try #require(same.dropFirst(2).first)
        let again = try await model.searchFix(
            id, edit: Edit(first: UInt32(next), count: 1, text: "werden.", wrong: "woorden", right: "werden"))
        #expect(again.proposals.count == same.count - 3)
    }

    @Test func aFixIsRememberedInTheChosenListInOneUndoStep() async throws {
        let (model, id) = try await imported()
        // Before the first fix: the context.
        #expect(model.lastRemember == .context)
        // The search after an import writes `applied` too: not while it is compared here.
        try await waitUntil { model.suggestionQueue.isEmpty && model.suggesting == nil }
        let undo = undoManager()
        let before = await model.transcript(for: id)
        let applied = model.recording(id)?.applied

        // This recording's own words, and the words its transcript is up to date with (D14).
        await step(undo) { await model.applyFix(id, edit: edit, remember: .recording, undo: undo) }
        #expect(model.recording(id)?.words?.map(\.text) == ["werden"])
        #expect(model.recording(id)?.words?.first?.alternatives == ["woorden"])
        #expect(model.recording(id)?.applied?.map(\.text) == ["werden"])
        #expect(model.lastRemember == .recording)
        #expect(undo.undoActionName == "Verbeteren" || undo.undoActionName == "Fix")
        await model.saved()
        let stored = try #require(await model.store.all().first { $0.id == id })
        #expect(stored.words == model.recording(id)?.words && stored.applied == model.recording(id)?.applied)
        undo.undo()
        #expect(model.recording(id)?.words == nil && model.recording(id)?.applied == applied)
        #expect(model.transcripts[id] == before)

        // The context's word list.
        let context = try #require(model.recording(id).map(model.context(of:)))
        await step(undo) { await model.applyFix(id, edit: edit, remember: .context, undo: undo) }
        #expect(model.context(context.id)?.terms.map(\.text) == ["werden"])
        #expect(model.context(context.id)?.terms.first?.alternatives == ["woorden"])
        #expect(model.recording(id)?.applied?.map(\.text) == ["werden"])
        #expect(model.recording(id)?.words == nil)
        #expect(model.lastRemember == .context)
        undo.undo()
        #expect(model.context(context.id)?.terms.isEmpty == true)
        #expect(model.recording(id)?.applied == applied)
        #expect(model.transcripts[id] == before)

        // A difference in case only is remembered without an alternative.
        await model.applyFix(
            id, edit: Edit(first: 0, count: 1, text: "Woorden.", wrong: "woorden", right: "Woorden"),
            remember: .context)
        #expect(model.context(context.id)?.terms.first?.alternatives == [])
        // A punctuation fix remembers nothing, and keeps the choice.
        model.lastRemember = .recording
        await model.applyFix(
            id, edit: Edit(first: 1, count: 1, text: "woorden,", wrong: ".", right: ","), remember: .nowhere)
        #expect(model.context(context.id)?.terms.count == 1 && model.recording(id)?.words == nil)
        #expect(model.lastRemember == .recording)
        model.lastRemember = .nowhere
        #expect(model.lastRemember == .nowhere)
        // A word list's id, as stored before contexts, means the context.
        defaults.set(UUID().uuidString, forKey: "FixWordList")
        #expect(model.lastRemember == .context)
    }
}
