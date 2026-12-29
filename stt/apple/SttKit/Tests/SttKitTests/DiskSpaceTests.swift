#if os(macOS)
import Foundation
import Testing
@testable import SttKit

struct DiskSpaceTests {
    /// Asked again with the same URL, away from a run loop, as sync does (on a disk image, where
    /// nothing else writes).
    @Test func freeSpaceIsAskedAnew() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitDisk-\(UUID().uuidString)")
        let image = base.appendingPathExtension("dmg")
        func hdiutil(_ arguments: String...) throws {
            let p = try Process.run(URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: arguments + ["-quiet"])
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
        }
        try hdiutil("create", "-size", "60m", "-fs", "APFS", "-volname", "nt-space", image.path)
        defer { try? FileManager.default.removeItem(at: image) }
        try hdiutil("attach", image.path, "-mountpoint", base.path, "-nobrowse")
        defer { try? hdiutil("detach", base.path, "-force") }

        let file = base.appendingPathComponent("file")
        let before = try #require(DiskSpace.system.available(base))
        try Data(count: 30_000_000).write(to: file)
        // What was written is only counted once it is on the disk.
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        try handle.close()
        let after = try #require(DiskSpace.system.available(base))
        #expect(after < before - 20_000_000)
    }
}
#endif
