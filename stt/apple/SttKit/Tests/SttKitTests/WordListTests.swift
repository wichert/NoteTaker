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

    @Test func aWordListFileHasOneTermPerLine() {
        let terms = WordList.parse(text: "# namen\nFluidAudio | fluid audio | floid audio\n\nSimplon\n")
        #expect(terms.map(\.text) == ["FluidAudio", "Simplon"])
        #expect(terms[0].alternatives == ["fluid audio", "floid audio"])
    }

    @Test func wordListsAreStored() async throws {
        #expect(await store.wordLists().isEmpty)
        let lists = [WordList(title: "Project Alfa", terms: [WordListTerm(text: "Simplon")])]
        try await store.saveWordLists(lists)
        #expect(await store.wordLists() == lists)
    }

    @Test func anImportWritesTheTermsOfItsWordList() async throws {
        let audio = syntheticAudio(seconds: 30, seed: 3)
        let wav = base.appendingPathComponent("overleg.wav")
        try writeWav(audio, to: wav)
        let plain = try await importing(wav, wordList: [])
        #expect(words(plain).contains("woorden."))
        let withList = try await importing(wav, wordList: [WordListTerm(text: "worden")])
        // Every "woorden." the fake engine wrote sounds like the term, and the fake scores let
        // the term win.
        #expect(!words(withList).contains("woorden."))
        #expect(words(withList).filter { $0.lowercased() == "worden." }.count
                == words(plain).filter { $0 == "woorden." }.count)
    }

    func importing(_ wav: URL, wordList: [WordListTerm]) async throws -> Transcript {
        let added = try await store.add(copying: wav, wordList: wordList)
        #expect(added.wordList == (wordList.isEmpty ? nil : wordList))
        for try await _ in RecordingImport.run(added, store: store, engines: .fake) {}
        return try #require(try await store.transcript(for: added.id))
    }

    @Test func aRecordingContinuesWithItsWordListAfterACrash() async throws {
        let wordList = [WordListTerm(text: "worden")]
        let recording = try await store.addRecording(title: "Overleg", wordList: wordList)
        let first = try await LiveRecording.open(recording, store: store, engines: .fake, mode: .record)
        try await record(audio[..<(60 * 16_000)], into: first)
        for await event in first.events {
            if case .status(let s) = event, s.duration == 60, s.backlog == 0 { break }
        }
        await first.abandon()
        // The recording read back from the store still has its word list.
        let stored = try #require(await store.all().first { $0.id == recording.id })
        #expect(stored.wordList == wordList)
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
