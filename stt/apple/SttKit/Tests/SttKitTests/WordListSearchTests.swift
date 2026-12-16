import Foundation
import Testing
@testable import SttKit

struct WordListSearchTests {
    func transcript(_ sentences: [String]) -> Transcript { CorrectionTests().transcript(sentences) }
    func texts(_ t: Transcript) -> [String] { t.segments.flatMap(\.sentences).map(\.text) }
    let audio = InMemoryAudio(syntheticAudio(seconds: 12, seed: 1))
    let sentences = ["dat zijn mooie woorden.", "het huis is grood.", "dat klopt."]

    func term(_ text: String, _ alternatives: [String] = [], before: UInt64? = nil, source: SuggestionSource = .recording)
        -> WordListSearchTerm
    {
        WordListSearchTerm(
            term: Term(text: text, alternatives: alternatives), source: source.label, beforeSegment: before)
    }

    @Test func aWordAddedAfterwardsBecomesASuggestion() async throws {
        let result = try await WordListSearches.find(
            transcript(sentences), terms: [term("worden")], language: .nl, audio: audio, asr: FakeAsrEngine())
        let list = Suggestions.list(result.transcript)
        #expect(list.map(\.oldText) == ["woorden."])
        #expect(list.map(\.newText) == ["worden."])
        #expect(list.map(\.kind) == [.wordList])
        #expect(list.map(\.source) == ["recording"])
        #expect(result.found == 1)
        #expect(result.verdicts.contains { $0.verdict == "kept" })
        // The words themselves are not changed.
        #expect(texts(result.transcript) == sentences)

        let written = try await WordListSearches.find(
            transcript(sentences), terms: [term("worden")], language: .nl, audio: audio,
            asr: FakeAsrEngine(preferWritten: true))
        #expect(Suggestions.list(written.transcript).isEmpty)
        #expect(written.found == 0)
    }

    @Test func wordsAddedMidwayAreLookedForBeforeTheirFirstSegment() async throws {
        let all = ["de eerste woorden.", "de tweede woorden.", "de derde woorden."]
        let worden = WordListTerm(text: "worden")
        let terms = WordListSearches.terms(
            merged: [worden], applied: [], midway: [MidwayTerm(text: "worden", fromSegment: 2)],
            source: { _ in .recording })
        #expect(terms.map(\.beforeSegment) == [2])
        let result = try await WordListSearches.find(
            transcript(all), terms: terms, language: .nl, audio: audio, asr: FakeAsrEngine())
        // Words 2 and 5: the first two segments; the third already had the word.
        #expect(Suggestions.list(result.transcript).map(\.first) == [2, 5])
    }

    @Test func acceptAllTakesOnlyWordListSuggestions() async throws {
        let model = FakeLanguageModel(fixes: [("grood", "groot")])
        let first = try await Suggestions.find(
            transcript(sentences), terms: [], audio: audio, asr: FakeAsrEngine(), model: model)
        let result = try await WordListSearches.find(
            first.transcript, terms: [term("worden")], language: .nl, audio: audio, asr: FakeAsrEngine())
        #expect(Suggestions.list(result.transcript).map(\.kind) == [.wordList, .model])

        let accepted = Suggestions.acceptAll(result.transcript, kind: .wordList)
        #expect(texts(accepted) == ["dat zijn mooie worden.", "het huis is grood.", "dat klopt."])
        #expect(accepted.segments[0].sentences[0].words[3].edited)
        #expect(Suggestions.list(accepted).map(\.newText) == ["groot."])
    }

    @Test func ignoredSuggestionsAndEditedWordsAreLeftAlone() async throws {
        let first = try await WordListSearches.find(
            transcript(sentences), terms: [term("worden"), term("groot")], language: .nl, audio: audio,
            asr: FakeAsrEngine())
        let list = Suggestions.list(first.transcript)
        #expect(list.map(\.newText) == ["worden.", "groot."])
        // "groot" ignored, "worden" taken over (so the word is edited): searching again finds nothing.
        let ignored = Suggestions.dismiss(first.transcript, id: list[1].id)
        let accepted = Suggestions.acceptAll(ignored, kind: .wordList)
        #expect(accepted.segments[0].sentences[0].words[3].edited)
        let again = try await WordListSearches.find(
            accepted, terms: [term("worden"), term("groot")], language: .nl, audio: audio, asr: FakeAsrEngine())
        #expect(Suggestions.list(again.transcript).isEmpty)
        #expect(again.found == 0)
    }

    @Test func sourcesReadBack() {
        let id = UUID()
        for source in [SuggestionSource.document("agenda.pdf"), .document("Uitnodiging: Stuurgroep"), .context(id), .recording] {
            #expect(SuggestionSource(label: source.label) == source)
        }
        #expect(SuggestionSource.document("agenda.pdf").label == "document:agenda.pdf")
        #expect(SuggestionSource.context(id).label == "context:\(id.uuidString)")
        #expect(SuggestionSource.recording.label == "recording")
        #expect(SuggestionSource(label: nil) == nil)
        #expect(SuggestionSource(label: "context:not-an-id") == nil)
        #expect(SuggestionSource(label: "something") == nil)
    }

    @Test func termsAreTheWordsNotYetApplied() {
        let context = UUID()
        let applied = [WordListTerm(text: "Kees"), WordListTerm(text: "FluidAudio", alternatives: ["fluid audio"])]
        let merged = [
            WordListTerm(text: "Kees"),
            WordListTerm(text: "FluidAudio", alternatives: ["fluid audio", "fluide audio"]),
            WordListTerm(text: "Notulist", source: "agenda.pdf"),
            WordListTerm(text: "worden"),
            WordListTerm(text: "Zuidrand"),
        ]
        let midway = [MidwayTerm(text: "worden", fromSegment: 3)]
        let terms = WordListSearches.terms(merged: merged, applied: applied, midway: midway) { term in
            if let source = term.source { return .document(source) }
            return term.text == "Zuidrand" ? .context(context) : .recording
        }
        // A new alternative counts; a word already applied as it is doesn't.
        #expect(terms.map(\.term.text) == ["FluidAudio", "Notulist", "worden", "Zuidrand"])
        #expect(terms[0].term.alternatives == ["fluid audio", "fluide audio"])
        #expect(terms.map(\.beforeSegment) == [nil, nil, 3, nil])
        #expect(terms.map(\.source) == ["recording", "document:agenda.pdf", "recording", "context:\(context.uuidString)"])

        // A midway word whose alternatives changed afterwards: its new alternative was never
        // used, so the whole transcript is searched.
        let changed = WordListSearches.terms(
            merged: [WordListTerm(text: "worden", alternatives: ["woorde"])], applied: [], midway: midway,
            source: { _ in .recording })
        #expect(changed.map(\.beforeSegment) == [nil])
        // Nothing new: nothing to search.
        #expect(WordListSearches.terms(merged: applied, applied: applied, midway: [], source: { _ in .recording }).isEmpty)
    }

    @Test func aWordAddedAgainMidwayIsLookedForAgain() {
        let worden = WordListTerm(text: "worden", source: "agenda.pdf")
        let terms = WordListSearches.terms(
            merged: [WordListTerm(text: "Kees"), worden], applied: [WordListTerm(text: "Kees"), WordListTerm(text: "worden")],
            midway: [MidwayTerm(text: "worden", fromSegment: 5), MidwayTerm(text: "weg", fromSegment: 2)],
            source: { $0.source.map(SuggestionSource.document) ?? .recording })
        // "weg" was taken off the list again: not searched.
        #expect(terms.map(\.term.text) == ["worden"])
        #expect(terms.map(\.beforeSegment) == [5])
        #expect(terms.map(\.source) == ["document:agenda.pdf"])
    }

    @Test func aMidwayWordCountsOnlyWithEveryAlternativeItHasNow() {
        func before(merged: WordListTerm, applied: [WordListTerm] = [], midway: [MidwayTerm]) -> [UInt64?] {
            WordListSearches.terms(merged: [merged], applied: applied, midway: midway, source: { _ in .recording })
                .map(\.beforeSegment)
        }
        // Used with more alternatives than it has now: still used from its first segment.
        #expect(before(
            merged: WordListTerm(text: "worden", alternatives: ["woorde"]),
            midway: [MidwayTerm(text: "worden", alternatives: ["woorde", "woorden"], fromSegment: 4)]) == [4])
        // Its latest entry decides: here it lost an alternative, so segments from 7 missed one.
        #expect(before(
            merged: WordListTerm(text: "worden", alternatives: ["woorde"]),
            midway: [MidwayTerm(text: "worden", alternatives: ["woorde"], fromSegment: 4),
                     MidwayTerm(text: "worden", fromSegment: 7)]) == [nil])
        #expect(before(
            merged: WordListTerm(text: "worden", alternatives: ["woorde"]),
            midway: [MidwayTerm(text: "worden", fromSegment: 4),
                     MidwayTerm(text: "worden", alternatives: ["woorde"], fromSegment: 7)]) == [7])
        // Given back midway without an alternative it got back afterwards: the whole transcript.
        let full = WordListTerm(text: "worden", alternatives: ["woorde"])
        #expect(before(merged: full, applied: [full], midway: [MidwayTerm(text: "worden", fromSegment: 5)]) == [nil])
    }

    @Test func aSuggestionSearchKeepsWordListSuggestions() async throws {
        let found = try await WordListSearches.find(
            transcript(sentences), terms: [term("worden", source: .document("agenda.pdf"))], language: .nl,
            audio: audio, asr: FakeAsrEngine())
        let result = try await Suggestions.find(
            found.transcript, terms: [], audio: audio, asr: FakeAsrEngine(),
            model: FakeLanguageModel(fixes: [("grood", "groot")]))
        let list = Suggestions.list(result.transcript)
        #expect(list.map(\.newText) == ["worden.", "groot."])
        #expect(list.map(\.kind) == [.wordList, .model])
        #expect(list.map(\.source) == ["document:agenda.pdf", nil])
        #expect(Set(list.map(\.id)).count == 2)
    }

    @Test func wordsWrittenInATranscript() {
        let t = transcript(["Met de planning van Kees.", "de kosten van FluidAudio."])
        #expect(Suggestions.written(["planning", "met de planning", "Kees", "kees", "FluidAudio", "Zuidrand"], in: t)
            == [true, true, true, false, true, false])
    }
}
