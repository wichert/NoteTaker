import SttKit
import SwiftUI

/// One context: its name, the language of its new recordings, words suggested for its list, and
/// its word list, with words from documents and the search for its words in all its recordings
/// (mockups 9 and 9b).
struct ContextView: View {
    @Bindable var model: AppModel
    let context: RecordingContext
    @Environment(\.undoManager) private var undo

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // No fixedSize on wrapping text here: a text that sizes its own height makes the split
            // view's layout loop, and the sidebar goes blank.
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    CommitField(
                        value: context.name, prompt: Text("Naam van de context", bundle: .module),
                        font: .title2.weight(.semibold)
                    ) { model.renameContext(context.id, to: $0, undo: undo) }
                    Text("\(model.recordings(in: context.id).count) opnames", bundle: .module)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Text("Taal", bundle: .module).foregroundStyle(.secondary)
                    Picker(selection: Binding(
                        get: { context.language },
                        set: { model.setLanguage($0, of: context.id, undo: undo) }
                    )) {
                        Text("Nederlands", bundle: .module).tag(SpokenLanguage.nl)
                        Text("Engels", bundle: .module).tag(SpokenLanguage.en)
                    } label: {
                        Text("Taal", bundle: .module)
                    }
                    .labelsHidden()
                    .fixedSize()
                    Text("voor nieuwe opnames", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.offersSync { ContextPrivacy(model: model, context: context) }
                // Suggestions are not in version 1 on iOS (ADR 0011).
                if model.showsSuggestions {
                    ForEach(model.wordSuggestions(for: context.id)) { word in
                        WordSuggestionCard(
                            suggestion: word, contextName: context.name,
                            dismiss: { model.dismissWordSuggestion(word, undo: undo) },
                            add: { model.addWordSuggestion(word, undo: undo) })
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Woordenlijst", bundle: .module).font(.headline)
                    Text("\(context.terms.count) woorden", bundle: .module)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    WordOrderMenu(model: model, target: .context(context.id))
                }
                .padding(.top, 4)
                searchRow
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 10)
            WordTable(model: model, target: .context(context.id))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(context.name)
        #if os(iOS)
        // The name is the page's own heading; the bar keeps it for the system.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
    }

    /// "Zoeken in alle opnames", standing out while some recordings miss the list's words; while
    /// it searches, how far it is (mockup 9b).
    @ViewBuilder private var searchRow: some View {
        if let search = model.contextSearch, search.context == context.id, !search.isFinished {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                // The texts keep their width; the bar takes what is left.
                Text("Zoeken in alle opnames van \(context.name)", bundle: .module)
                    .lineLimit(1)
                    .layoutPriority(1)
                ProgressView(value: Double(search.done), total: Double(max(search.ids.count, 1)))
                    .frame(minWidth: 40)
                Text(verbatim: [
                    String(localized: "\(search.done) van \(search.ids.count) opnames doorzocht", bundle: .module),
                    String(localized: "\(search.found) suggesties", bundle: .module),
                ].joined(separator: " · "))
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .layoutPriority(1)
                Button { model.stopSearchAll() } label: { Text("Stoppen", bundle: .module) }
            }
        } else {
            let new = model.newWords(in: context.id)
            HStack(spacing: 8) {
                Button { model.addDocumentsRequest = .context(context.id) } label: {
                    Label { Text("Stukken toevoegen…", bundle: .module) } icon: { Image(systemName: "doc.badge.plus") }
                }
                // What it finds are suggestions: not in version 1 on iOS (ADR 0011).
                if model.showsSuggestions {
                    if new > 0 {
                        searchButton.buttonStyle(.borderedProminent)
                        Text("\(new) nieuwe woorden. Opnames worden nagekeken als je ze opent.", bundle: .module)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        searchButton
                    }
                }
            }
        }
    }

    private var searchButton: some View {
        Button { model.searchAll(in: context.id) } label: {
            Label { Text("Zoeken in alle opnames", bundle: .module) } icon: { Image(systemName: "magnifyingglass") }
        }
        .disabled(!model.recordings(in: context.id).contains { $0.state == .ready })
    }
}
