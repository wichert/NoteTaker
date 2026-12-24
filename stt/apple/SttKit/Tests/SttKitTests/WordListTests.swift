import Foundation
import Testing
@testable import SttKit

struct WordListTests {
    let base: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitWords-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    var store: RecordingStore { RecordingStore(baseDirectory: base) }
    let audio = syntheticAudio(seconds: 120, seed: 7)

    func words(_ t: Transcript) -> [String] {
        t.segments.flatMap(\.sentences).flatMap(\.words).map(\.text)
    }

    func record(_ samples: ArraySlice<Float>, into live: LiveRecording) async throws {
        var i = samples.startIndex
        while i < samples.endIndex {
            let end = min(i + 1_600, samples.endIndex)
            try await live.append(Array(samples[i..<end]))
            i = end
        }
    }

    @Test func listsInUseGiveEachTermOnce() {
        let lists = [
            WordList(title: "Project Alfa", terms: [
                WordListTerm(text: "FluidAudio", alternatives: ["fluid audio"]), WordListTerm(text: " "),
            ]),
            WordList(title: "Uit", terms: [WordListTerm(text: "Notulist")], inUse: false),
            WordList(title: "Team", terms: [WordListTerm(text: "FluidAudio", alternatives: ["floid audio"])]),
        ]
        let terms = WordList.terms(inUse: lists)
        #expect(terms.map(\.text) == ["FluidAudio"])
        #expect(terms[0].alternatives == ["fluid audio", "floid audio"])
    }

    @Test func mergedListsGiveEachWordOnce() {
        let own = [
            WordListTerm(text: "Van der Steen", alternatives: ["van der steen"], source: "agenda.pdf"),
            WordListTerm(text: " Zuidrand ", alternatives: [" ", "zuid rand"]),
            WordListTerm(text: ""),
        ]
        let context = [
            WordListTerm(text: "Zuidrand", alternatives: ["zuid rand", "zuidrant"], source: "notulen.docx"),
            WordListTerm(text: "Van der Steen", alternatives: ["fan der steen"]),
            WordListTerm(text: "RIVM", source: "brief.pdf"),
        ]
        let merged = WordListTerm.merged([own, context])
        // The recording's own list first; each text once.
        #expect(merged.map(\.text) == ["Van der Steen", "Zuidrand", "RIVM"])
        // The first entry's id and source win; alternatives are combined, without empty ones.
        #expect(merged[0].id == own[0].id && merged[0].source == "agenda.pdf")
        #expect(merged[0].alternatives == ["van der steen", "fan der steen"])
        #expect(merged[1].id == own[1].id && merged[1].source == nil)
        #expect(merged[1].alternatives == ["zuid rand", "zuidrant"])
        #expect(merged[2].source == "brief.pdf")
        #expect(WordListTerm.merged([]).isEmpty)
    }

    @Test func addedWordsAreNewOrChanged() {
        let applied = [
            WordListTerm(text: "Zuidrand", alternatives: ["zuid rand"]),
            WordListTerm(text: "Notulist"),
            WordListTerm(text: "Kees"),
        ]
        // Nothing changed (another id, the alternatives in another order: the same words).
        let same = [
            WordListTerm(text: "Kees"), WordListTerm(text: "Notulist"),
            WordListTerm(text: "Zuidrand", alternatives: ["zuid rand"]),
        ]
        #expect(WordListTerm.added(from: applied, to: same).isEmpty)
        let merged = [
            // A new alternative counts.
            WordListTerm(text: "Zuidrand", alternatives: ["zuidrant", "zuid rand"]),
            WordListTerm(text: "Notulist"),
            // A new word, and a changed spelling ("Kees" became "Cees"; "Kees" was removed).
            WordListTerm(text: "RIVM"),
            WordListTerm(text: "Cees"),
        ]
        #expect(WordListTerm.added(from: applied, to: merged).map(\.text) == ["Zuidrand", "RIVM", "Cees"])
        #expect(WordListTerm.added(from: [], to: merged) == merged)
        #expect(WordListTerm.added(from: merged, to: []).isEmpty)
    }

    @Test func aWordFromADocumentKeepsItsSource() throws {
        let term = WordListTerm(text: "Zuidrand", source: "agenda.pdf")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let back = try JSONDecoder().decode(WordListTerm.self, from: encoder.encode(term))
        #expect(back == term)
        // A word typed in has no source key; older files read without one.
        let typed = String(decoding: try encoder.encode(WordListTerm(text: "Kees")), as: UTF8.self)
        #expect(!typed.contains("source"))
        let old = try JSONDecoder().decode(WordListTerm.self, from: Data(#"{"text":"Kees"}"#.utf8))
        #expect(old.source == nil && old.alternatives.isEmpty)
    }

    @Test func aWordKeepsTheDateItWasAdded() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000.75)
        let term = WordListTerm(text: "Zuidrand", source: "agenda.pdf", added: now)
        // To the second, as the library's files write it.
        #expect(term.added == Date(timeIntervalSince1970: 1_800_000_000))
        // contexts.json and recording.json give the same word back.
        let contexts = [RecordingContext(name: "Algemeen", terms: [term, WordListTerm(text: "Kees")])]
        try await store.saveContexts(contexts)
        #expect(try await store.contexts(defaultName: "Algemeen") == contexts)
        let recording = try await store.addRecording(title: "Overleg", words: [term], applied: [term])
        let stored = try #require(await store.all().first { $0.id == recording.id })
        #expect(stored.words == [term] && stored.applied == [term])
        // Left out without a date; merging keeps the first entry's.
        let typed = String(decoding: try JSONEncoder().encode(WordListTerm(text: "Kees")), as: UTF8.self)
        #expect(!typed.contains("added"))
        let later = WordListTerm(text: "Zuidrand", added: now.addingTimeInterval(60))
        #expect(WordListTerm.merged([[term], [later]]).map(\.added) == [term.added])
        // The date is no change of the word.
        #expect(WordListTerm.added(from: [WordListTerm(text: "Zuidrand")], to: [later]).isEmpty)
    }

    @Test func aWordListFileHasOneTermPerLine() {
        let terms = WordList.parse(text: "# namen\nFluidAudio | fluid audio | floid audio\n\nSimplon\n")
        #expect(terms.map(\.text) == ["FluidAudio", "Simplon"])
        #expect(terms[0].alternatives == ["fluid audio", "floid audio"])
    }

    @Test func anImportWritesTheTermsOfItsWordList() async throws {
        let audio = syntheticAudio(seconds: 30, seed: 3)
        let wav = base.appendingPathComponent("overleg.wav")
        try writeWav(audio, to: wav)
        let plain = try await importing(wav, applied: [])
        #expect(words(plain).contains("woorden."))
        let withList = try await importing(wav, applied: [WordListTerm(text: "worden")])
        // Every "woorden." the fake engine wrote sounds like the term, and the fake scores let
        // the term win.
        #expect(!words(withList).contains("woorden."))
        #expect(words(withList).filter { $0.lowercased() == "worden." }.count
                == words(plain).filter { $0 == "woorden." }.count)
    }

    func importing(_ wav: URL, applied: [WordListTerm]) async throws -> Transcript {
        let added = try await store.add(copying: wav, applied: applied)
        #expect(added.applied == (applied.isEmpty ? nil : applied))
        for try await _ in RecordingImport.run(added, store: store, engines: .fake) {}
        return try #require(try await store.transcript(for: added.id))
    }

    @Test func aRecordingContinuesWithItsWordListAfterACrash() async throws {
        let wordList = [WordListTerm(text: "worden")]
        let recording = try await store.addRecording(title: "Overleg", applied: wordList)
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await record(audio[..<(60 * 16_000)], into: first)
        for await event in first.events {
            if case .status(let s) = event, s.duration == 60, s.backlog == 0 { break }
        }
        await first.abandon()
        // The recording read back from the store still has its word list.
        let stored = try #require(await store.all().first { $0.id == recording.id })
        #expect(stored.applied == wordList)
        let second = try await LiveRecording.open(stored, store: store, engines: .fake, mode: .record)
        try await record(audio[(60 * 16_000)...], into: second)
        _ = try await second.finish()
        let saved = try #require(try await store.transcript(for: recording.id))
        // Also after the restart: everything the fake engine heard as "woorden." became the term.
        #expect(!words(saved).contains("woorden."))
        #expect(words(saved).contains { $0.lowercased() == "worden." })
    }
}

/// 16-bit mono WAV at 16 kHz.
func writeWav(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples.count * 2))
    data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
    put(UInt32(16_000)); put(UInt32(32_000)); put(UInt16(2)); put(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); put(UInt32(samples.count * 2))
    for s in samples { put(Int16(max(-1, min(1, s)) * 32_767)) }
    try data.write(to: url)
}
