import Foundation
#if os(iOS)
import UIKit
#endif

/// One JSON object per line in Documents/sync-trial.jsonl (Mac: ~/Library/Logs/SyncTrial/…), and the
/// last lines for the screen. No names, no sound: only times and states.
@MainActor @Observable
final class Log {
    private(set) var lines: [String] = []
    private let file: FileHandle?
    let device: String

    init(device: String, name: String = "sync-trial.jsonl") {
        self.device = device
        #if os(macOS)
        let folder = URL.libraryDirectory.appending(path: "Logs/SyncTrial")
        #else
        let folder = URL.documentsDirectory
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        if !FileManager.default.fileExists(atPath: url.path) {
            // Readable while the phone is locked, which is when it matters.
            FileManager.default.createFile(
                atPath: url.path, contents: nil,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        file = try? FileHandle(forWritingTo: url)
        _ = try? file?.seekToEnd()
    }

    func add(_ event: String, _ values: [String: Any] = [:]) {
        var all = values
        all["event"] = event
        all["at"] = Date.now.timeIntervalSince1970
        all["device"] = device
        #if os(iOS)
        all["platform"] = "ios"
        all["battery"] = Double(UIDevice.current.batteryLevel)
        all["charging"] = UIDevice.current.batteryState != .unplugged
        all["front"] = UIApplication.shared.applicationState == .active
        all["locked"] = !UIApplication.shared.isProtectedDataAvailable
        #else
        all["platform"] = "mac"
        #endif
        guard let data = try? JSONSerialization.data(withJSONObject: all, options: [.sortedKeys]) else { return }
        try? file?.write(contentsOf: data + Data("\n".utf8))
        let shown = values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        lines.append("\(Date.now.formatted(date: .omitted, time: .standard)) \(event) \(shown)")
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }
}
