import Foundation

/// The device a recording was made on (ADR 0012), with the name it had then.
public struct RecordingDevice: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID, name: String) {
        self.id = id
        self.name = name
    }
}

/// A stretch of time in which a recording really recorded. `end` is nil while it goes on, and
/// after a crash.
public struct RecordedStretch: Codable, Hashable, Sendable {
    public var start: Date
    public var end: Date?

    /// Whole seconds, as the library's files keep them.
    public init(start: Date, end: Date? = nil) {
        self.start = Date(timeIntervalSince1970: start.timeIntervalSince1970.rounded(.down))
        self.end = end.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    /// How long two recordings recorded at the same time, in seconds.
    public static func overlap(_ a: [RecordedStretch], _ b: [RecordedStretch]) -> TimeInterval {
        var total = 0.0
        for x in a {
            for y in b {
                guard let xEnd = x.end, let yEnd = y.end else { continue }
                total += max(0, min(xEnd, yEnd).timeIntervalSince(max(x.start, y.start)))
            }
        }
        return total
    }

    public static func length(_ stretches: [RecordedStretch]) -> TimeInterval {
        stretches.reduce(0) { $0 + max(0, $1.end?.timeIntervalSince($1.start) ?? 0) }
    }
}

extension RecordingStore {
    nonisolated var deviceURL: URL { root.deletingLastPathComponent().appendingPathComponent("device.json") }

    /// This device, made the first time with the name the system gives. The file is left out of
    /// backups: a phone restored from another one is another device.
    public func device(systemName: String) throws -> RecordingDevice {
        if let data = try? Data(contentsOf: deviceURL), let device = try? decoder.decode(RecordingDevice.self, from: data) {
            // The app may have stopped between writing it and this.
            try? leaveDeviceOutOfBackups()
            return device
        }
        let device = RecordingDevice(id: UUID(), name: systemName)
        try saveDevice(device)
        return device
    }

    public func saveDevice(_ device: RecordingDevice) throws {
        try FileManager.default.createDirectory(
            at: deviceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(device).write(to: deviceURL, options: .atomic)
        try leaveDeviceOutOfBackups()
    }

    private func leaveDeviceOutOfBackups() throws {
        var url = deviceURL, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
