import NoteTakerUI
import SwiftUI

/// The iPhone and iPad app (ADR 0011): a thin `@main` around NoteTakerUI, like the Mac's.
@main
struct NoteTakerApp: App {
    @State private var model = AppModel.live()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                // A sound or video file opened "in Notulist" (Files, Voice Memos, the share sheet)
                // is imported into the current context, as on the Mac; one that opens the app
                // waits until its library is read, and is transcribed once the models are there.
                .onOpenURL { url in
                    Task { await model.open([url]) }
                }
        }
    }
}
