import SttKit
import SwiftUI

/// "3 suggesties": words the transcript probably got wrong, each to listen to, ignore or take
/// over (mockup 4, ADR 0007).
struct SuggestionsView: View {
    let model: AppModel
    let recording: UUID
    let suggestions: [Suggestion]
    let player: PlayerModel?
    /// Show this suggestion's place in the transcript.
    let reveal: (Suggestion) -> Void
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.suggesting == recording {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Suggesties zoeken…", bundle: .module)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                if suggestions.isEmpty && model.suggesting != recording {
                    Text("Geen suggesties. Alles lijkt te kloppen.", bundle: .module)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(suggestions, id: \.id) { suggestion in
                    SuggestionCard(
                        suggestion: suggestion,
                        playing: player?.isPlaying(suggestion.id) ?? false,
                        listen: player.map { player in { player.listen(to: .init(suggestion)) } },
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
            }
            .padding(14)
        }
        .navigationTitle(Text("\(suggestions.count) suggesties", bundle: .module))
    }
}

private struct SuggestionCard: View {
    let suggestion: Suggestion
    /// Its words are being listened to: the button stops them.
    let playing: Bool
    let listen: (() -> Void)?
    let dismiss: () -> Void
    let accept: () -> Void

    /// "~~de deadline van maar~~ → **de deadline van maart**"
    private var change: AttributedString {
        var old = AttributedString(suggestion.oldText)
        old.strikethroughStyle = .single
        old.foregroundColor = .secondary
        var arrow = AttributedString("  →  ")
        arrow.foregroundColor = .secondary
        var new = AttributedString(suggestion.newText)
        new.inlinePresentationIntent = .stronglyEmphasized
        return old + arrow + new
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
    }
}

extension PlayerModel.Snippet {
    /// A suggestion's words and when they are said.
    init(_ suggestion: Suggestion) {
        self.init(
            id: suggestion.id, words: Int(suggestion.first)..<Int(suggestion.first + suggestion.count),
            start: suggestion.start, end: suggestion.end)
    }
}
