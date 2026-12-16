import Foundation
import Testing
@testable import SttKit

/// Contexts in `contexts.json`, the migration from `word-lists.json`, and the fields ADR 0010
/// adds to `recording.json`.
struct ContextTests {
    let base: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitContexts-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    var store: RecordingStore { RecordingStore(baseDirectory: base) }
    var wordListsURL: URL { base.appendingPathComponent("word-lists.json") }
    var migratedURL: URL { base.appendingPathComponent("word-lists.migrated.json") }
    var contextsURL: URL { base.appendingPathComponent("contexts.json") }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    func raw(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }

    /// The file's identity and modification date: a save (atomic) changes both.
    func version(_ url: URL) throws -> [String] {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return ["\(attributes[.systemFileNumber] ?? "")", "\(attributes[.modificationDate] ?? "")"]
    }

    let lists = [
        WordList(title: "Project Alfa", terms: [WordListTerm(text: "FluidAudio", alternatives: ["fluid audio"])]),
        WordList(title: "Oud project", terms: [WordListTerm(text: "Notulist")], inUse: false),
        WordList(title: "Team", terms: [
            WordListTerm(text: "FluidAudio", alternatives: ["floid audio"]), WordListTerm(text: "Kees"),
        ]),
    ]

    @Test func anEmptyLibraryGetsAlgemeen() async throws {
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.count == 1)
        #expect(contexts[0].name == "Algemeen" && contexts[0].language == .nl)
        #expect(contexts[0].terms.isEmpty && contexts[0].dismissed.isEmpty)
        // Saved: the next call gives the same context.
        #expect(try await store.contexts(defaultName: "General") == contexts)
        #expect(!(try raw(contextsURL)).contains("migratedFrom"))
    }

    @Test func wordListsAreMigratedOnce() async throws {
        try await store.saveWordLists(lists)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen", "Oud project"])
        #expect(contexts.allSatisfy { $0.language == .nl })
        // The lists in use, merged, go to Algemeen.
        #expect(contexts[0].terms.map(\.text) == ["FluidAudio", "Kees"])
        #expect(contexts[0].terms[0].alternatives == ["fluid audio", "floid audio"])
        // A list not in use is a context of its own, with its id.
        #expect(contexts[1].id == lists[1].id && contexts[1].terms == lists[1].terms)
        #expect(!exists(wordListsURL) && exists(migratedURL))
        #expect(try raw(contextsURL).contains(#""migratedFrom" : "word-lists.json""#))

        let before = try version(contextsURL)
        #expect(try await store.contexts(defaultName: "Algemeen") == contexts)
        #expect(try version(contextsURL) == before)
        #expect(exists(migratedURL))
    }

    @Test func aMigrationInterruptedAfterSavingFinishesTheRename() async throws {
        // The app stopped after saving contexts.json and before renaming word-lists.json.
        let saved = [RecordingContext(name: "Algemeen", terms: [WordListTerm(text: "FluidAudio")])]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(ContextsFile(contexts: saved, migratedFrom: "word-lists.json")).write(to: contextsURL)
        try await store.saveWordLists(lists)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        // Not merged again: the file already holds the migration's result.
        #expect(contexts == saved)
        #expect(!exists(wordListsURL) && exists(migratedURL))
    }

    @Test func wordListsAreNotLostWhenContextsCameFromElsewhere() async throws {
        let other = RecordingContext(name: "Zuidrand", language: .en)
        try await store.saveContexts([
            RecordingContext(name: "Algemeen", terms: [WordListTerm(text: "Kees", alternatives: ["kaas"])]), other,
        ])
        try await store.saveWordLists(lists)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen", "Zuidrand", "Oud project"])
        #expect(contexts[0].terms.map(\.text) == ["Kees", "FluidAudio"])
        #expect(contexts[1] == other)
        #expect(contexts[2].id == lists[1].id)
        #expect(!exists(wordListsURL) && exists(migratedURL))
        // Once: the next call changes nothing.
        #expect(try await store.contexts(defaultName: "Algemeen") == contexts)
    }

    @Test func aContextsFileWithoutContextsGetsAlgemeen() async throws {
        try Data(#"{"contexts": []}"#.utf8).write(to: contextsURL)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen"])
        #expect(try await store.contexts(defaultName: "General") == contexts)

        // Next to word lists, they are taken in as for any other file.
        try Data(#"{"contexts": []}"#.utf8).write(to: contextsURL)
        try await store.saveWordLists(lists)
        let migrated = try await store.contexts(defaultName: "Algemeen")
        #expect(migrated.map(\.name) == ["Algemeen", "Oud project"])
        #expect(migrated[0].terms.map(\.text) == ["FluidAudio", "Kees"])
        #expect(!exists(wordListsURL) && exists(migratedURL))
        #expect(try await store.contexts(defaultName: "Algemeen") == migrated)
    }

    @Test func aMigrationThatCannotSaveGivesItsResult() async throws {
        try await store.saveWordLists(lists)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path) }
        do {
            _ = try await store.contexts(defaultName: "Algemeen")
            Issue.record("contexts.json was saved in a read-only folder")
        } catch let error as ContextsNotSaved {
            #expect(error.contexts.map(\.name) == ["Algemeen", "Oud project"])
            #expect(error.contexts[0].terms.map(\.text) == ["FluidAudio", "Kees"])
        }
        #expect(exists(wordListsURL) && !exists(contextsURL) && !exists(migratedURL))
    }

    @Test func aRecordingUsesItsLanguage() async throws {
        let words = [WordListTerm(text: "Zuidrand", alternatives: ["zuid rand"])]
        let english = try await store.addRecording(title: "Meeting", language: .en, applied: words)
        #expect(english.language == .en && english.spokenLanguage == .en)
        let live = try await LiveRecording.open(english, store: store, engines: .fake, mode: .record)
        let config = await live.hostConfig()
        await live.abandon()
        #expect(config.language == .en)
        #expect(config == liveConfig().with(wordList: words, language: .en))
        #expect(LiveRecording.config(for: english, mode: .finish) == importConfig().with(wordList: words, language: .en))
        let imported = try await store.add(copying: try FileTranscriptionTests().writeWav(seconds: 2), language: .en)
        #expect(RecordingImport.config(for: imported) == importConfig().with(wordList: [], language: .en))

        // Dutch: the settings are as before.
        let dutch = try await store.addRecording(title: "Overleg", applied: words)
        #expect(dutch.language == nil && dutch.spokenLanguage == .nl)
        let nl = try await LiveRecording.open(dutch, store: store, engines: .fake, mode: .record)
        #expect(await nl.hostConfig() == liveConfig().with(wordList: words))
        await nl.abandon()
        #expect(liveConfig().language == .nl && importConfig().language == .nl)
        #expect(RecordingImport.config(for: dutch) == importConfig().with(wordList: words))
    }

    @Test func aDamagedContextsFileIsKeptAside() async throws {
        try Data(#"{"contexts": [{ niet af"#.utf8).write(to: contextsURL)
        try await store.saveWordLists(lists)
        // Read as missing: the word lists that are still there are migrated.
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen", "Oud project"])
        let aside = base.appendingPathComponent("contexts.damaged.json")
        #expect(try raw(aside) == #"{"contexts": [{ niet af"#)
        try await store.saveContexts(contexts)
        #expect(try raw(aside) == #"{"contexts": [{ niet af"#)
    }

    @Test func aDamagedWordListFileIsKeptAsideWhenMigrating() async throws {
        try Data("[{ niet af".utf8).write(to: wordListsURL)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen"] && contexts[0].terms.isEmpty)
        #expect(try raw(base.appendingPathComponent("word-lists.damaged.json")) == "[{ niet af")
        #expect(!exists(wordListsURL) && exists(contextsURL))
    }

    @Test func aSecondDamagedContextsFileKeepsTheFirst() async throws {
        try Data(#"{"contexts": [{ eerste"#.utf8).write(to: contextsURL)
        _ = try await store.contexts(defaultName: "Algemeen")
        try Data(#"{"contexts": [{ tweede"#.utf8).write(to: contextsURL)
        _ = try await store.contexts(defaultName: "Algemeen")
        #expect(try raw(base.appendingPathComponent("contexts.damaged.json")) == #"{"contexts": [{ eerste"#)
        #expect(try raw(base.appendingPathComponent("contexts.damaged-2.json")) == #"{"contexts": [{ tweede"#)
    }

    @Test func wordListsThatCannotBeReadStayForTheNextLaunch() async throws {
        // A folder in its place: it exists, but reading it fails.
        try FileManager.default.createDirectory(at: wordListsURL, withIntermediateDirectories: true)
        let first = try await store.contexts(defaultName: "Algemeen")
        #expect(first.map(\.name) == ["Algemeen"])
        #expect(exists(wordListsURL) && !exists(base.appendingPathComponent("word-lists.migrated.json")))
        // Readable again: the next launch takes the lists in.
        try FileManager.default.removeItem(at: wordListsURL)
        try await store.saveWordLists(lists)
        let contexts = try await store.contexts(defaultName: "Algemeen")
        #expect(contexts.map(\.name) == ["Algemeen", "Oud project"])
        #expect(!exists(wordListsURL))
    }

    @Test func contextsAreStored() async throws {
        let contexts = [
            RecordingContext(name: "Algemeen"),
            RecordingContext(
                name: "Stuurgroep", language: .en,
                terms: [WordListTerm(text: "Zuidrand", alternatives: ["zuid rand"], source: "agenda.pdf")],
                dismissed: ["Notulist"]),
        ]
        try await store.saveContexts(contexts)
        let back = try await store.contexts(defaultName: "Algemeen")
        #expect(back == contexts)
        #expect(back[1].language == .en && back[1].dismissed == ["Notulist"])
        #expect(back[1].terms[0].source == "agenda.pdf")
        let json = try raw(contextsURL)
        #expect(json.contains(#""language" : "en""#) && !json.contains("migratedFrom"))
        // A file that is a bare array, or a context with only an id and a name, reads too.
        let id = UUID()
        try Data(#"[{"id":"\#(id.uuidString)","name":"Oud"}]"#.utf8).write(to: contextsURL)
        #expect(try await store.contexts(defaultName: "Algemeen") == [RecordingContext(id: id, name: "Oud")])
    }

    @Test func aRecordingWithoutAKnownContextIsInTheFirst() async throws {
        let contexts = [RecordingContext(name: "Algemeen"), RecordingContext(name: "Zuidrand")]
        let inSecond = try await store.addRecording(title: "a", context: contexts[1].id)
        let none = try await store.addRecording(title: "b")
        let unknown = try await store.addRecording(title: "c", context: UUID())
        #expect(RecordingStore.context(of: inSecond, in: contexts) == contexts[1])
        #expect(RecordingStore.context(of: none, in: contexts) == contexts[0])
        #expect(RecordingStore.context(of: unknown, in: contexts) == contexts[0])
        // The unknown id is kept as it is.
        #expect(await store.all().first { $0.id == unknown.id }?.contextId == unknown.contextId)
    }

    @Test func olderRecordingsReadTheirWordListAsApplied() async throws {
        let id = UUID(), termId = UUID()
        try FileManager.default.createDirectory(at: store.folder(for: id), withIntermediateDirectories: true)
        let json = """
            {"id":"\(id.uuidString)","title":"Oud","createdAt":"2026-12-01T10:00:00Z",
             "importedAt":"2026-12-01T10:00:00Z","duration":12,"audioFileName":"audio.m4a",
             "originalFileName":"","state":"ready","wordCount":3,
             "wordList":[{"id":"\(termId.uuidString)","text":"worden","alternatives":["woorden"]}]}
            """
        try Data(json.utf8).write(to: store.metadataURL(for: id))
        let old = try #require(await store.all().first)
        #expect(old.applied == [WordListTerm(id: termId, text: "worden", alternatives: ["woorden"])])
        #expect(old.spokenLanguage == .nl && old.language == nil)
        #expect(old.words == nil && old.contextId == nil && old.midway == nil && old.spoken == nil)
        try await store.save(old)
        let saved = try raw(store.metadataURL(for: id))
        #expect(saved.contains(#""applied""#) && !saved.contains("wordList"))
        #expect(try #require(await store.all().first) == old)
    }

    @Test func aNewRecordingLeavesEmptyFieldsOut() async throws {
        let context = UUID()
        let plain = try await store.addRecording(title: "Overleg", context: context)
        let json = try raw(store.metadataURL(for: plain.id))
        #expect(json.contains(#""contextId" : "\#(context.uuidString)""#))
        for key in ["language", "words", "applied", "midway", "spoken", "wordList", "source", "isDamaged"] {
            #expect(!json.contains("\"\(key)\""), "\(key)")
        }
        let words = [WordListTerm(text: "Zuidrand", source: "agenda.pdf")]
        let english = try await store.addRecording(
            title: "Meeting", context: context, language: .en, words: words, applied: words, source: .meeting)
        let en = try raw(store.metadataURL(for: english.id))
        #expect(en.contains(#""language" : "en""#) && en.contains(#""source" : "agenda.pdf""#))
        #expect(en.contains(#""words""#) && en.contains(#""applied""#))
        var stored = try #require(await store.all().first { $0.id == english.id })
        #expect(stored == english)
        // Midway and spoken words round trip.
        stored.midway = [MidwayTerm(text: "Notulist", fromSegment: 4)]
        stored.spoken = words
        try await store.save(stored)
        #expect(await store.all().first { $0.id == english.id } == stored)
        #expect(try raw(store.metadataURL(for: english.id)).contains(#""fromSegment" : 4"#))
    }
}
