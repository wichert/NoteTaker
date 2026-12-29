import Testing
@testable import SttKit

/// The core's merge of two edited versions (sync), through the bindings: its rules are tested in
/// `merge/tests.rs`.
struct TranscriptMergeTests {
    static func transcript(_ words: [String], speaker: UInt32) -> Transcript {
        let words = words.enumerated().map { i, text in
            Word(text: text, start: Double(i) * 0.3, end: Double(i) * 0.3 + 0.2, confidence: 0.9)
        }
        let sentence = Sentence(
            start: 0, end: words.last!.end, text: words.map(\.text).joined(separator: " "), words: words,
            speaker: speaker)
        return Transcript(
            schemaVersion: 2, duration: 3,
            segments: [Segment(id: 1, start: 0, end: sentence.end, status: .final, sentences: [sentence])],
            speakers: [Speaker(id: speaker, name: nil)])
    }

    @Test func aFixAndANameFromTwoDevicesBothStay() {
        let base = Self.transcript(["Met", "fluid", "audio."], speaker: 1)
        let mac = transcriptEditWords(transcript: base, first: 1, count: 2, text: "FluidAudio.")
        let phone = transcriptRenameSpeaker(transcript: base, id: 1, name: "Anna")
        for prefer in [MergeSide.mine, .theirs] {
            let merged = transcriptMerge(base: base, mine: mac, theirs: phone, prefer: prefer)
            #expect(merged.segments[0].sentences.map(\.text) == ["Met FluidAudio."])
            #expect(merged.speakers == [Speaker(id: 1, name: "Anna")])
        }
    }

    /// What a device stores and sends is JSON: the words must still be recognized as the same.
    @Test func versionsReadBackFromJSONMerge() throws {
        let base = Self.transcript(["Dag", "Jan", "en", "Piet."], speaker: 1)
        func stored(_ t: Transcript) throws -> Transcript { try transcriptFromJson(json: transcriptToJson(transcript: t)) }
        let mine = try stored(transcriptEditWords(transcript: base, first: 1, count: 1, text: "Jaan"))
        let theirs = try stored(transcriptEditWords(transcript: base, first: 3, count: 1, text: "Pieter."))
        let merged = transcriptMerge(base: try stored(base), mine: mine, theirs: theirs, prefer: .mine)
        #expect(merged.segments[0].sentences.map(\.text) == ["Dag Jaan en Pieter."])
    }
}
