import RecordingActivity
import SwiftUI
import WidgetKit

/// The recording's Live Activity (ADR 0011): the widget extension only draws it. Its views, its
/// attributes and its intents are in the RecordingActivity library, which the app links too. Its
/// App Intents metadata comes with the library, statically linked into both: no
/// `AppIntentsPackage` here or in the app.
@main
struct RecordingActivityBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
    }
}
