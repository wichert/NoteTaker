import SttKit
import SwiftUI

/// The main window: the one-time setup until the speech models are on this Mac, then the library.
public struct RootView: View {
    @State private var model: AppModel

    public init(model: AppModel = .live()) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        Group {
            if model.libraryInUse {
                ContentUnavailableView {
                    Label { Text("Notulist is al geopend", bundle: .module) } icon: { Image(systemName: "macwindow.on.rectangle") }
                } description: {
                    Text("Er draait al een ander exemplaar van Notulist. Ga daar verder en stop dit exemplaar.", bundle: .module)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch model.setup {
                case .ready: LibraryView(model: model)
                default: SetupView(model: model)
                }
            }
        }
        .task { await model.start() }
    }
}
