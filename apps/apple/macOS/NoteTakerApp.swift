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
                .onAppear {
                    delegate.model = model
                    delegate.open = { urls in Task { await model.importFiles(urls) } }
                }
        }
        .commands { HelpCommands() }

        Window(Text("Zelftest"), id: "self-test") {
            SelfTestView()
        }
        .windowResizability(.contentSize)
    }
}

/// Files opened with the app (Finder's Open With, or dropped on the Dock icon) are imported.
/// Quitting during a recording ends it properly first.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.active != nil else { return .terminateNow }
        Task {
            await model.stopRecording()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
