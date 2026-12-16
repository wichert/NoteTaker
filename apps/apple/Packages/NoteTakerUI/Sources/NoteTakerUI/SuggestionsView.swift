import SttKit
import SwiftUI

/// "3 suggesties": words the transcript probably got wrong, each to listen to, ignore or take
/// over (mockup 4, ADR 0007); those from word lists say where the word comes from, and can be
/// taken over all at once (mockup 11). After them, words to add to the context's list (ADR 0010
/// section 5).
struct SuggestionsView: View {
    let model: AppModel
    let recording: UUID
    let suggestions: [Suggestion]
    let player: PlayerModel?
    /// The suggestion being looked at: its card is outlined.
    var looking: UInt32?
    /// Show this suggestion's place in the transcript, and highlight its words.
    let reveal: (Suggestion) -> Void
    @Environment(\.undoManager) private var undoManager

    private var words: [AppModel.WordSuggestion] { model.wordSuggestions(after: recording) }

    var body: some View {
        let words = words
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if suggestions.contains(where: { $0.kind == .wordList }) {
                    HStack {
                        Spacer()
                        Button {
                            Task { await model.acceptWordListSuggestions(recording, undo: undoManager) }
                        } label: {
                            Text("Alles overnemen uit woordenlijsten", bundle: .module)
                        }
                        .buttonStyle(.link)
                        .font(.callout)
                    }
                }
                if model.suggesting == recording {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Suggesties zoeken…", bundle: .module)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                if suggestions.isEmpty && words.isEmpty && model.suggesting != recording {
                    Text("Geen suggesties. Alles lijkt te kloppen.", bundle: .module)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(suggestions, id: \.id) { suggestion in
                    let playing = player?.isPlaying(suggestion.id) ?? false
                    SuggestionCard(
                        suggestion: suggestion, source: source(of: suggestion), looking: looking == suggestion.id,
                        playing: playing,
                        listen: player.map { player in
                            {
                                if !playing { reveal(suggestion) }
                                player.listen(to: .init(suggestion))
                            }
                        },
                        dismiss: {
                            Task { await model.dismissSuggestion(recording, suggestion: suggestion.id, undo: undoManager) }
                        },
                        accept: {
                            Task { await model.acceptSuggestion(recording, suggestion: suggestion.id, undo: undoManager) }
                        }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { reveal(suggestion) }
                }
                ForEach(words) { word in
                    WordSuggestionCard(
                        suggestion: word, contextName: model.context(word.context)?.name ?? "",
                        dismiss: { model.dismissWordSuggestion(word, undo: undoManager) },
                        add: { model.addWordSuggestion(word, undo: undoManager) })
                }
            }
            .padding(14)
        }
        .navigationTitle(Text("\(suggestions.count + words.count) suggesties", bundle: .module))
    }

    /// "staat in agenda.pdf": where a word-list suggestion's word comes from, as the card says it.
    private func source(of suggestion: Suggestion) -> String? {
        guard suggestion.kind == .wordList else { return nil }
        switch SuggestionSource(label: suggestion.source) {
        case .document(let name): return String(localized: "staat in \(name)", bundle: .module)
        case .context(let id):
            guard let name = model.context(id)?.name else { return nil }
            return String(localized: "staat in de woordenlijst van \(name)", bundle: .module)
        case .recording: return String(localized: "woord van deze opname", bundle: .module)
        case nil: return nil
        }
    }
}

/// "„Wijnholds” komt voor in 3 opnames van Zuidrand. Toevoegen aan de woordenlijst van
/// Zuidrand?" (mockup 9), next to a recording's suggestions and on the context's page.
struct WordSuggestionCard: View {
    let suggestion: AppModel.WordSuggestion
    let contextName: String
    let dismiss: () -> Void
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(
                    "„\(suggestion.text)” komt voor in \(suggestion.recordings) opnames van \(contextName). Toevoegen aan de woordenlijst van \(contextName)?",
                    bundle: .module)
            } icon: {
                Image(systemName: "sparkles")
            }
            HStack(spacing: 8) {
                Spacer()
                Button(action: dismiss) { Text("Negeren", bundle: .module) }
                Button(action: add) { Text("Toevoegen", bundle: .module) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SuggestionCard: View {
    let suggestion: Suggestion
    /// For a word-list suggestion: where its word comes from.
    let source: String?
    /// Its words are highlighted in the transcript.
    let looking: Bool
    /// Its words are being listened to: the button stops them.
    let playing: Bool
    let listen: (() -> Void)?
    let dismiss: () -> Void
    let accept: () -> Void

    /// "~~de deadline van maar~~ → **de deadline van maart**", and for a word list's
    /// " · staat in agenda.pdf".
    private var change: AttributedString {
        var old = AttributedString(suggestion.oldText)
        old.strikethroughStyle = .single
        old.foregroundColor = .secondary
        var arrow = AttributedString("  →  ")
        arrow.foregroundColor = .secondary
        var new = AttributedString(suggestion.newText)
        new.inlinePresentationIntent = .stronglyEmphasized
        guard let source else { return old + arrow + new }
        var from = AttributedString(" · " + source)
        from.foregroundColor = .secondary
        from.font = .caption
        return old + arrow + new + from
    }

    /// The words around it, with the suggested ones underlined.
    private var context: AttributedString {
        var old = AttributedString(suggestion.oldText)
        old.underlineStyle = .single
        let before = suggestion.before.isEmpty ? "" : "…\(suggestion.before) "
        let after = suggestion.after.isEmpty ? "" : " \(suggestion.after)…"
        return AttributedString(before) + old + AttributedString(after)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(change).font(.body)
            if suggestion.kind == .spelling {
                Text("Zo gespeld in de rest van het verslag", bundle: .module)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(context)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack(spacing: 8) {
                if let listen {
                    Button(action: listen) {
                        if playing {
                            Label { Text("Stoppen", bundle: .module) } icon: { Image(systemName: "stop.fill") }
                        } else {
                            Label { Text("Beluisteren", bundle: .module) } icon: { Image(systemName: "play.fill") }
                        }
                    }
                }
                Spacer()
                Button(action: dismiss) { Text("Negeren", bundle: .module) }
                Button(action: accept) { Text("Overnemen", bundle: .module) }
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            if looking {
                RoundedRectangle(cornerRadius: 10).strokeBorder(TextHighlight.suggestionOutline, lineWidth: 2)
            }
        }
    }
}

extension Suggestion {
    /// Its words, by place among all the transcript's words.
    var words: Range<Int> { Int(first)..<Int(first + count) }
}

extension PlayerModel.Snippet {
    /// A suggestion's words and when they are said.
    init(_ suggestion: Suggestion) {
        self.init(
            id: suggestion.id, words: suggestion.words,
            start: suggestion.start, end: suggestion.end)
    }
}
