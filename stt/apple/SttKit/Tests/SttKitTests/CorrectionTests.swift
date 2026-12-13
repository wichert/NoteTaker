import Foundation
import Testing
@testable import SttKit

struct CorrectionTests {
    /// One sentence per segment, 4 s apart, with words spread over 3 s.
    func transcript(_ sentences: [String]) -> Transcript {
        var t = emptyTranscript(duration: Double(sentences.count) * 4)
        t.segments = sentences.enumerated().map { i, text in
            let start = Double(i) * 4
            let parts = text.split(separator: " ").map(String.init)
            let step = 3 / Double(parts.count)
            let words = parts.enumerated().map { k, w in
                Word(text: w, start: start + Double(k) * step, end: start + Double(k + 1) * step, confidence: 0.9)
            }
            let sentence = Sentence(start: start, end: start + 3, text: text, words: words, speaker: nil)
            return Segment(id: UInt64(i), start: start, end: start + 3.5, status: .final, sentences: [sentence])
        }
        return t
    }

    func texts(_ t: Transcript) -> [String] { t.segments.flatMap(\.sentences).map(\.text) }

    let edit = Edit(first: 1, count: 2, text: "FluidAudio", wrong: "fluid audio", right: "FluidAudio")
    let audio = InMemoryAudio(syntheticAudio(seconds: 12, seed: 1))
    let sentences = ["met fluid audio gewerkt.", "Fluid audio, in de zaal.", "de fluide audio versie."]

    @Test func findsTheSameWordsAndWordsThatSoundAlike() async throws {
        let search = try await Corrections.search(
            transcript(sentences), edit: edit, audio: audio, asr: FakeAsrEngine())
        // Fake scores tie, so the second may take "de" along; real scores decide.
        #expect(search.proposals.count == 2)
        #expect(search.proposals.first?.oldText == "Fluid audio,")
        #expect(search.proposals.last?.oldText.hasSuffix("fluide audio") == true)
        #expect(search.proposals.map(\.same) == [true, false])
        #expect(search.proposals.map(\.checked) == [true, true])
        let fixed = search.apply(accepted: [search.proposals[0].id])
        #expect(texts(fixed) == ["met FluidAudio gewerkt.", "FluidAudio, in de zaal.", "de fluide audio versie."])
        #expect(fixed.segments[1].sentences[0].words[0].edited)
    }

    @Test func theAudioDecidesAboutWordsThatSoundAlike() async throws {
        let search = try await Corrections.search(
            transcript(sentences), edit: edit, audio: audio, asr: FakeAsrEngine(preferWritten: true))
        #expect(search.proposals.map(\.oldText) == ["Fluid audio,"])
    }

    @Test func aPlainEditLocksItsWords() {
        let t = Corrections.edit(transcript(["de deadline van maar."]), first: 3, count: 1, text: "maart.")
        #expect(texts(t) == ["de deadline van maart."])
        #expect(t.segments[0].sentences[0].words.map(\.edited) == [false, false, false, true])
    }
}
