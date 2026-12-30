import AppKit
import NoteTakerUI
import Sparkle
import SwiftUI

@main
struct NoteTakerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.live()
    @StateObject private var updates = Updates()
    @Environment(\.openWindow) private var openWindow
    /// The library's window: the Archief menu brings it up, also after it was closed.
    private static let library = "library"

    var body: some Scene {
        Window(Text("Notulist"), id: Self.library) {
            RootView(model: model)
                .frame(minWidth: 760, minHeight: 480)
                .onAppear {
                    delegate.model = model
                    // Into the current context (ADR 0010), as an import from the menu.
                    delegate.open = { urls in Task { await model.open(urls) } }
                }
                // iCloud tells of what changed on another device (ADR 0012); nobody sees that.
                .onChange(of: model.wantsPushes, initial: true) { _, on in
                    if on { NSApplication.shared.registerForRemoteNotifications() }
                }
        }
        .commands {
            LibraryCommands(model: model, window: Self.library)
            UpdateCommands(updates: updates)
            HelpCommands()
        }

        Settings {
            SettingsView(model: model) { openWindow(id: Self.library) }
        }

        Window(Text("Zelftest"), id: "self-test") {
            SelfTestView()
        }
        .windowResizability(.contentSize)
    }
}

/// Files opened with the app (Finder's Open With, or dropped on the Dock icon) are imported.
/// Quitting during a recording ends it properly first, and waits for changes still being saved.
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

    /// In front again: what the other devices changed meanwhile (ADR 0012).
    func applicationDidBecomeActive(_ notification: Notification) {
        model?.inUse(true)
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        Task { await model?.changesArrived() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            if model.active != nil { await model.stopRecording() }
            await model.saved()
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

/// Automatic updates (ADR 0008): Sparkle reads the appcast in `SUFeedURL` (Info.plist) and checks
/// each update's signature with `SUPublicEDKey`. It runs only in Release builds and never under
/// tests, so a Debug build or a test run never looks for updates.
@MainActor
final class Updates: ObservableObject {
    static let enabled: Bool = {
        #if DEBUG
        return false
        #else
        return NSClassFromString("XCTestCase") == nil
            && !(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "").isEmpty
        #endif
    }()

    private let controller: SPUStandardUpdaterController?
    @Published private(set) var canCheck = false

    init() {
        guard Self.enabled else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() { controller?.checkForUpdates(nil) }
}

/// "Zoeken naar updates…" in the app menu, below "Over Notulist".
struct UpdateCommands: Commands {
    @ObservedObject var updates: Updates

    var body: some Commands {
        if Updates.enabled {
            CommandGroup(after: .appInfo) {
                Button("Zoeken naar updates…") { updates.check() }
                    .disabled(!updates.canCheck)
            }
        }
    }
}
