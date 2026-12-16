import Foundation
import Testing
@testable import SttKit

struct GlossaryTests {
    /// The fake model's pieces, plus digits and a little punctuation, so every word of the
    /// agenda can be spelled.
    let pieces = fakePieces() + (0...9).map(String.init) + ["-", "'", "&", ":", ",", "(", ")"]

    let agenda = """
        Agenda stuurgroep Zuidrand
        Datum: 12-03-2025, 14:00 uur

        Aanwezig: Marieke van der Steen (voorzitter), Jan Bakker, Pieter de Wit
        1. Opening
        2. Planning
        Marieke van der Steen licht de planning toe.
        Daarna zegt Van der Steen dat de AERIUS-berekening bijna klaar is.
        De stikstofdepositie wordt opnieuw berekend door het RIVM.
        3. Aansluiting
        Rijkswaterstaat werkt aan de A27.
        """

    func texts(_ terms: [FoundTerm]) -> [String] { terms.map(\.text) }

    @Test func rulesFindTheNamesInAnAgenda() {
        let terms = Glossary.rules(agenda, pieces: pieces, language: .nl)
        let found = texts(terms)
        for name in ["Marieke van der Steen", "Van der Steen", "Jan Bakker", "Pieter de Wit", "Zuidrand",
                     "RIVM", "A27", "AERIUS-berekening", "Rijkswaterstaat"] {
            #expect(found.contains(name), "\(name)")
        }
        for word in ["Datum", "Opening", "Daarna", "12-03-2025", "14:00"] {
            #expect(!found.contains(word), "\(word)")
        }
        #expect(terms.first { $0.text == "Marieke van der Steen" }?.reason == .names)
        #expect(terms.first { $0.text == "Marieke van der Steen" }?.count == 2)
        #expect(terms.first { $0.text == "RIVM" }?.reason == .abbreviation)
        // Several-word names first.
        #expect(terms.first?.reason == .names)
    }

    @Test func theModelAddsWordsTheRulesMissed() async throws {
        // No pieces: only capitals and shapes count, so a name at a line start is the model's.
        let text = "Bewonersavond\nSchonauwen\nDe Commissie m.e.r. geeft advies over de planning."
        let rules = Glossary.rules(text, pieces: [], language: .nl)
        #expect(!texts(rules).contains("Schonauwen"))
        #expect(!texts(rules).contains("Commissie m.e.r."))

        let model = FakeLanguageModel(terms: ["Schonauwen", "de Commissie m.e.r."])
        let shown = Shown()
        let result = try await Glossary.find(
            text, pieces: [], language: .nl, model: model, rulesFound: { shown.set($0) })
        #expect(shown.terms == rules)
        #expect(texts(result.terms).contains("Schonauwen"))
        #expect(texts(result.terms).contains("Commissie m.e.r."))
        #expect(result.terms.first { $0.text == "Schonauwen" }?.reason == .model)
        #expect(rules.allSatisfy(result.terms.contains))
        #expect(result.verdicts.map(\.verdict) == ["kept", "kept"])
        #expect(!model.jobs.isEmpty)
        #expect(model.jobs.allSatisfy { $0.kind == .terms && $0.language == .nl })
    }

    @Test func anUnavailableModelGivesTheRules() async throws {
        let rules = Glossary.rules(agenda, pieces: pieces, language: .nl)
        // Not on this Mac, or not for Dutch.
        for model in [FakeLanguageModel(available: false), FakeLanguageModel(languages: [.en])] {
            let result = try await Glossary.find(agenda, pieces: pieces, language: .nl, model: model)
            #expect(result.terms == rules)
            #expect(result.verdicts.isEmpty)
            #expect(model.jobs.isEmpty)
        }
        #expect(!FakeLanguageModel(available: false).isAvailable(for: .en))
        #expect(!FakeLanguageModel(available: false).isAvailable)
    }

    @Test func wordsCarryTheirSource() {
        let found = Glossary.rules(agenda, pieces: pieces, language: .nl)
        let words = Glossary.words(found, source: "agenda.pdf")
        #expect(words.map(\.text) == texts(found))
        #expect(words.allSatisfy { $0.source == "agenda.pdf" && $0.alternatives.isEmpty })

        // Two documents as one list, each word once, within the limit.
        let other = Glossary.rules("Overleg met Jan Bakker en het RIVM over Houten.", pieces: pieces, language: .nl)
        let merged = Glossary.merge([found, other])
        #expect(Set(texts(merged)).count == merged.count)
        #expect(texts(merged).contains("Houten"))
        #expect(merged.first { $0.text == "Jan Bakker" }?.count == 2)
        #expect(Glossary.merge([found, other], limit: 3).count == 3)
    }
}

/// What `rulesFound` was given.
private final class Shown: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [FoundTerm] = []
    func set(_ terms: [FoundTerm]) { lock.withLock { value = terms } }
    var terms: [FoundTerm] { lock.withLock { value } }
}
