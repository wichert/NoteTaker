import Foundation

/// Free space where recordings are kept (ADR 0004: about 230 MB per hour of recording for
/// `audio-16k.f32`, plus `audio.m4a`). Tests pass a fixed amount.
public struct DiskSpace: Sendable {
    /// Bytes free on the volume holding `url`, as far as the app can use them (macOS frees
    /// purgeable space for it); nil when unknown.
    public var available: @Sendable (URL) -> Int64?

    public init(available: @escaping @Sendable (URL) -> Int64?) { self.available = available }

    public static let system = DiskSpace { url in
        var url = url
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        // A URL remembers its first answer, and only a run loop makes it forget: sync, which asks
        // with the same URL each time, would never hear that there is room again.
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // "Important usage" counts space macOS can free (purgeable files) but reads 0 on some
        // volumes, a disk image among them; the plain figure is what is free right now.
        let important = values?.volumeAvailableCapacityForImportantUsage
        let plain = values?.volumeAvailableCapacity.map(Int64.init)
        if important == nil && plain == nil { return nil }
        return max(important ?? 0, plain ?? 0)
    }

    public static func fixed(_ bytes: Int64) -> DiskSpace { DiskSpace { _ in bytes } }

    /// What an hour of recording takes: the 16 kHz file plus the AAC file for playback.
    public static let bytesPerHour: Int64 = 16_000 * 4 * 3_600 + 32_000 / 8 * 3_600
    /// Below this, starting a recording asks first: there may not be room for an hour.
    public static let warnBelow: Int64 = 500_000_000
    /// Below this, a recording stops (and is kept): finishing it needs some room too.
    public static let stopBelow: Int64 = 100_000_000

    /// How much free space is left, measured against what recordings need.
    public enum Level: Sendable, Equatable {
        case enough
        /// Room for less than about an hour.
        case low
        /// No room to record.
        case full
    }

    public func level(at url: URL) -> Level {
        guard let free = available(url) else { return .enough }
        if free < Self.stopBelow { return .full }
        if free < Self.warnBelow { return .low }
        return .enough
    }
}

public enum RecordingError: Error, Equatable {
    /// The disk is (nearly) full: recording stopped. What was recorded is kept.
    case diskFull
}

extension Error {
    /// A write failed because the disk is full.
    var isDiskFull: Bool {
        if let r = self as? RecordingError { return r == .diskFull }
        if let c = self as? CocoaError { return c.code == .fileWriteOutOfSpace }
        if let p = self as? POSIXError { return p.code == .ENOSPC || p.code == .EDQUOT }
        let ns = self as NSError
        if ns.domain == NSPOSIXErrorDomain { return ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT) }
        if let under = ns.userInfo[NSUnderlyingErrorKey] as? Error { return under.isDiskFull }
        return false
    }
}
