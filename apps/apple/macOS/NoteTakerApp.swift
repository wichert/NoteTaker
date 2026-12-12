import AppKit
import NoteTakerUI
import SwiftUI

@main
struct NoteTakerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.live()

    var body: some Scene {
        Window(Text("Notulist"), id: "library") {
            RootView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                .onAppear { delegate.open = { urls in Task { await model.importFiles(urls) } } }
        }
        .commands { HelpCommands() }

        Window(Text("Zelftest"), id: "self-test") {
            SelfTestView()
        }
        .windowResizability(.contentSize)
    }
}

/// Files opened with the app (Finder's Open With, or dropped on the Dock icon) are imported.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var pending: [URL] = []
    var open: (([URL]) -> Void)? {
        didSet {
            guard let open, !pending.isEmpty else { return }
            open(pending)
            pending = []
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let open { open(urls) } else { pending += urls }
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
