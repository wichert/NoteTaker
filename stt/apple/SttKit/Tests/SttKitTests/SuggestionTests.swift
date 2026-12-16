import Foundation
import Testing
@testable import SttKit

struct SuggestionTests {
    func transcript(_ sentences: [String]) -> Transcript { CorrectionTests().transcript(sentences) }
    func texts(_ t: Transcript) -> [String] { t.segments.flatMap(\.sentences).map(\.text) }
    let audio = InMemoryAudio(syntheticAudio(seconds: 12, seed: 1))

    @Test func findsTakesOverAndIgnoresSuggestions() async throws {
        let model = FakeLanguageModel(fixes: [("van maar", "van maart"), ("bestaat niet", "bestaat nie"), ("grood", "groot")])
        let result = try await Suggestions.find(
            transcript(["de deadline van maar.", "het huis is grood.", "dat klopt."]), terms: [],
            audio: audio, asr: FakeAsrEngine(), model: model)
        #expect(model.prompts.count == 1)
        let list = Suggestions.list(result.transcript)
        #expect(list.map(\.newText) == ["van maart.", "groot."])
        #expect(result.verdicts.contains { $0.oldText == "bestaat niet" && $0.verdict == "not in the text" })

        let accepted = Suggestions.accept(result.transcript, id: list[0].id)
        #expect(texts(accepted) == ["de deadline van maart.", "het huis is grood.", "dat klopt."])
        let dismissed = Suggestions.dismiss(accepted, id: list[1].id)
        #expect(Suggestions.list(dismissed).isEmpty)

        // Ignored ones are not made again.
        let again = try await Suggestions.find(
            dismissed, terms: [], audio: audio, asr: FakeAsrEngine(), model: model)
        #expect(Suggestions.list(again.transcript).isEmpty)
    }

    @Test func theAudioCanOverruleTheModel() async throws {
        let result = try await Suggestions.find(
            transcript(["de deadline van maar."]), terms: [], audio: audio,
            asr: FakeAsrEngine(preferWritten: true), model: FakeLanguageModel(fixes: [("maar", "maart")]))
        #expect(Suggestions.list(result.transcript).isEmpty)
        #expect(result.verdicts.map(\.verdict) == ["audio disagrees"])
    }

    @Test func withoutAModelNamesAreStillChecked() async throws {
        let sentences = ["toen zei Kees dat hij kwam.", "maar Cees wist het niet.", "en Cees bleef thuis.", "dus Cees ging."]
        let model = FakeLanguageModel(available: false)
        let result = try await Suggestions.find(
            transcript(sentences), terms: [], audio: InMemoryAudio(syntheticAudio(seconds: 16, seed: 1)),
            asr: FakeAsrEngine(), model: model)
        #expect(model.prompts.isEmpty)
        let list = Suggestions.list(result.transcript)
        #expect(list.map(\.oldText) == ["Kees"])
        #expect(list.map(\.kind) == [.spelling])
    }

    @Test func theModelIsUsedOnlyForItsLanguages() async throws {
        let sentences = ["then Kees said he would come.", "but Cees did not know.", "and Cees stayed home.", "so Cees left."]
        let model = FakeLanguageModel(fixes: [("come", "comb")])
        let dutchOnly = FakeLanguageModel(languages: [.nl])
        #expect(dutchOnly.isAvailable)
        #expect(!dutchOnly.isAvailable(for: .en))
        let result = try await Suggestions.find(
            transcript(sentences), terms: [], audio: InMemoryAudio(syntheticAudio(seconds: 16, seed: 1)),
            asr: FakeAsrEngine(), model: dutchOnly, language: .en)
        #expect(dutchOnly.jobs.isEmpty)
        // The names are still checked.
        let list = Suggestions.list(result.transcript)
        #expect(list.map(\.oldText) == ["Kees"])
        #expect(list.map(\.kind) == [.spelling])

        // A model for English is asked, in English.
        _ = try await Suggestions.find(
            transcript(sentences), terms: [], audio: InMemoryAudio(syntheticAudio(seconds: 16, seed: 1)),
            asr: FakeAsrEngine(), model: model, language: .en)
        #expect(model.jobs.map(\.language) == [.en])
        #expect(model.jobs.map(\.kind) == [.fixes])
    }

    @Test func aBlockTooLongIsAskedAgainInHalves() async throws {
        let sentences = (0..<20).map { "dit is zin nummer \($0) van de opname." }
        let model = FakeLanguageModel(answers: [.tooLong])
        _ = try await Suggestions.find(
            transcript(sentences), terms: [], audio: InMemoryAudio(syntheticAudio(seconds: 80, seed: 1)),
            asr: FakeAsrEngine(), model: model)
        #expect(model.prompts.count == 3)
    }
}
