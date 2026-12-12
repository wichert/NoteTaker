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
            switch model.setup {
            case .ready: LibraryView(model: model)
            default: SetupView(model: model)
            }
        }
        .task { await model.start() }
    }
}
