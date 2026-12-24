import SttKit
import SwiftUI

/// The order a word list is shown in: a choice of the device, for every list. The list itself
/// keeps its own order, which counts when lists are merged and for the core.
public enum WordOrder: String, CaseIterable, Sendable {
    case alphabetical, document, added

    static let key = "WordOrder"

    /// The words as shown: in one group, or by document a group for each. The words typed in come
    /// first, then the documents by name. Words that sort the same keep the list's order.
    func groups(of terms: [WordListTerm], locale: Locale = .current) -> [WordGroup] {
        guard !terms.isEmpty else { return [] }
        func precedes(_ a: String, _ b: String) -> Bool {
            a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .numeric], locale: locale) == .orderedAscending
        }
        switch self {
        case .alphabetical:
            return [WordGroup(origin: nil, terms: terms.sorted { precedes($0.text, $1.text) })]
        case .document:
            var documents: [String] = []
            for case let source? in terms.map(\.source) where !documents.contains(source) { documents.append(source) }
            let origins = [.typed] + documents.sorted(by: precedes).map(WordGroup.Origin.document)
            return origins.compactMap { origin in
                let own = terms.filter { WordGroup.Origin($0) == origin }
                return own.isEmpty ? nil : WordGroup(origin: origin, terms: own.sorted { precedes($0.text, $1.text) })
            }
        case .added:
            // Words from before the date was kept stay in front, in the list's order.
            return [WordGroup(origin: nil, terms: terms.sorted { ($0.added ?? .distantPast) < ($1.added ?? .distantPast) })]
        }
    }
}

/// Words shown together: a document's, those typed in, or (`origin` nil) the whole list.
struct WordGroup: Identifiable, Equatable {
    enum Origin: Hashable {
        case typed
        case document(String)

        init(_ term: WordListTerm) { self = term.source.map(Self.document) ?? .typed }
    }

    let origin: Origin?
    let terms: [WordListTerm]
    var id: Origin? { origin }

    /// The group's title; empty for the whole list, which has none.
    var title: Text {
        switch origin {
        case .document(let name): Text(verbatim: name)
        case .typed: Text("Zelf toegevoegd", bundle: .module)
        case nil: Text(verbatim: "")
        }
    }
}

/// The choice of ``WordOrder``.
struct WordOrderPicker: View {
    @Bindable var model: AppModel

    var body: some View {
        Picker(selection: $model.wordOrder) {
            ForEach(WordOrder.allCases, id: \.self) { order in
                switch order {
                case .alphabetical: Text("Alfabetisch", bundle: .module)
                case .document: Text("Per document", bundle: .module)
                case .added: Text("Op datum toegevoegd", bundle: .module)
                }
            }
        } label: {
            Text("Volgorde", bundle: .module)
        }
        .pickerStyle(.menu)
    }
}

/// ``WordOrderPicker`` at the end of the heading above a ``WordTable``; in a narrow window without
/// its label.
struct WordOrderMenu: View {
    let model: AppModel
    let target: AppModel.WordTarget

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text("Volgorde", bundle: .module).foregroundStyle(.secondary)
                picker
            }
            picker
        }
        .disabled(model.words(of: target).isEmpty)
    }

    private var picker: some View {
        WordOrderPicker(model: model)
            .labelsHidden()
            .fixedSize()
    }
}
