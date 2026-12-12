import NoteTakerUI
import SwiftUI

@main
struct NoteTakerApp: App {
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .frame(minWidth: 720, minHeight: 440)
        }
        .commands { HelpCommands() }

        Window(Text("Zelftest"), id: "self-test") {
            SelfTestView()
        }
        .windowResizability(.contentSize)
    }
}

private struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Zelftest uitvoeren") { openWindow(id: "self-test") }
        }
    }
}
