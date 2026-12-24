import NoteTakerUI
import SwiftUI
import UIKit

/// The iPhone and iPad app (ADR 0011): a thin `@main` around NoteTakerUI, like the Mac's.
@main
struct NoteTakerApp: App {
    @State private var model: AppModel
    @Environment(\.scenePhase) private var phase

    init() {
        let model = AppModel.live()
        // Finishing a recording, or an import, goes on when the person leaves the app.
        model.backgroundWork = ContinuedProcessing()
        // Suggestions come later on iOS (ADR 0011): none are looked for, and none are shown.
        model.showsSuggestions = false
        // The recording on the Lock Screen and in the Dynamic Island, with Pause and Stop.
        model.showRecordingsOutsideTheApp()
        // A recording that stays paused after a call says so.
        model.pauseWarning = PauseNotification()
        _model = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                // A sound or video file opened "in Notulist" (Files, Voice Memos, the share sheet)
                // is imported into the current context, as on the Mac; one that opens the app
                // waits until its library is read, and is transcribed once the models are there.
                // A tap on the Live Activity (notetaker://recording/<id>) shows its recording.
                .onOpenURL { url in
                    Task { await model.open([url]) }
                }
                // What was recorded is on disk before the system may end the app (ADR 0004, 0011).
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    Task { await model.syncRecording() }
                }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { Task { await model.syncRecording() } }
            if phase == .active {
                // A recording that couldn't go on in the background after a call can now.
                model.resumeAfterInterruption()
                // A Live Activity that couldn't be made in the background can be now.
                model.refreshRecordingStatus()
            }
        }
        // The screen stays on while the models download (mockup 4c), whichever window shows it.
        .onChange(of: model.keepsScreenOn, initial: true) { _, on in
            UIApplication.shared.isIdleTimerDisabled = on
        }
    }
}
