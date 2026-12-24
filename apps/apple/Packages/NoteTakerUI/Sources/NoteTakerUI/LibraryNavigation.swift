import Foundation
import SttKit
import SwiftUI

/// How the library is laid out (ADR 0011): the iPhone's stack in a compact width (every iPhone, an
/// iPad in a narrow Split View or Slide Over), the Mac's split view otherwise (the Mac, a
/// full-screen iPad, upright or not). The one test for it: the library, the recording screen and
/// the pages all go by it.
enum LibraryLayout: Equatable, Sendable {
    case stack
    case split

    #if os(iOS)
    init(_ sizeClass: UserInterfaceSizeClass?) {
        self = sizeClass == .compact ? .stack : .split
    }
    #endif
}

extension EnvironmentValues {
    /// The library's layout where a view is shown (``LibraryLayout``).
    var libraryLayout: LibraryLayout {
        #if os(iOS)
        LibraryLayout(horizontalSizeClass)
        #else
        .split
        #endif
    }
}

/// A page of the iPhone's library stack (mockups-ios 1 and 6), as `NavigationStack` pushes it.
/// The path follows the model's selection both ways (``path(for:from:in:)``): what the person
/// opens becomes the selection, and a recording selected elsewhere (a new one, an interrupted one
/// at launch, the Live Activity's link) opens on its context's page.
enum LibraryRoute: Hashable, Sendable {
    /// A context's page with its recordings (1b).
    case context(UUID)
    /// A recording's transcript (3a).
    case recording(UUID)
    /// A context's word list (6a).
    case wordList(UUID)
    /// One word of a context's list (6b).
    case word(context: UUID, term: UUID)

    /// What the library holds, for the path: the context a recording is shown in (nil for an id
    /// that is no recording), and whether an id is a context's.
    struct Library {
        var contextOf: @MainActor (UUID) -> UUID?
        var isContext: @MainActor (UUID) -> Bool
    }

    /// The context or recording the page shows, as the model's selection; none for the pages of a
    /// context's words, which keep their context's.
    var selection: UUID? {
        switch self {
        case .context(let id), .recording(let id): id
        case .wordList, .word: nil
        }
    }

    /// The selection a path shows: that of its last context or recording page, nil at the root.
    static func selection(of path: [LibraryRoute]) -> UUID? {
        path.last { $0.selection != nil }?.selection
    }

    /// The path that shows `selection`, from the path shown now: that one while it still shows it
    /// (with a context's word list pushed, or a recording opened from the search results); else a
    /// context's page, or a recording's on its context's page. Nil goes back to what is left of
    /// the path once what was deleted is gone, else to the root.
    @MainActor static func path(for selection: UUID?, from current: [LibraryRoute], in library: Library) -> [LibraryRoute] {
        var valid: [LibraryRoute] = []
        for route in current {
            guard route.exists(after: valid.last, in: library) else { break }
            valid.append(route)
        }
        if valid.count == current.count, Self.selection(of: current) == selection { return current }
        guard let id = selection else { return valid.count < current.count ? valid : [] }
        if library.isContext(id) { return [.context(id)] }
        if let context = library.contextOf(id) { return [.context(context), .recording(id)] }
        return valid
    }

    /// Whether the page's context or recording is still there, and a recording pushed on a
    /// context's page is still in that context.
    @MainActor private func exists(after previous: LibraryRoute?, in library: Library) -> Bool {
        switch self {
        case .context(let id), .wordList(let id), .word(let id, _):
            return library.isContext(id)
        case .recording(let id):
            guard let context = library.contextOf(id) else { return false }
            if case .context(let shown) = previous { return shown == context }
            return true
        }
    }
}

extension LibraryRoute.Library {
    @MainActor init(_ model: AppModel) {
        self.init(
            contextOf: { id in model.recording(id).map { model.context(of: $0).id } },
            isContext: { model.context($0) != nil })
    }
}

/// What the library's search finds (mockups-ios 1c): the contexts whose name or one of whose words
/// matches, with all their recordings, and the recordings whose name matches, under their context.
@MainActor
struct LibrarySearch {
    let model: AppModel
    /// The text searched for, without spaces around it; empty: no search.
    let query: String

    init(model: AppModel, text: String) {
        self.model = model
        query = text.trimmingCharacters(in: .whitespaces)
    }

    /// Whether the context's name or one of its words matches the search.
    func matches(_ context: RecordingContext) -> Bool {
        context.name.localizedStandardContains(query) || context.terms.contains { $0.text.localizedStandardContains(query) }
    }

    /// The context's recordings the search finds: all of them when the context itself matches.
    func visible(in context: RecordingContext) -> [Recording] {
        let recordings = model.recordings(in: context.id)
        guard !query.isEmpty, !matches(context) else { return recordings }
        return recordings.filter { $0.title.localizedStandardContains(query) }
    }

    /// The contexts shown: all of them without a search, else those it finds something in.
    var contexts: [RecordingContext] {
        guard !query.isEmpty else { return model.sidebarContexts }
        return model.sidebarContexts.filter { matches($0) || !visible(in: $0).isEmpty }
    }
}
