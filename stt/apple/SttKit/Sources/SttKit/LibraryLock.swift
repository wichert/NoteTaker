import Foundation

/// Keeps a second copy of the app (another build, or one started from the disk image while one
/// from Applications runs) from writing to the same library: both would save recordings and
/// contexts (`contexts.json`, with their word lists) over each other. Held for as long as the
/// lock object lives; the system lets go when the process ends, a crash included.
public final class LibraryLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    /// Takes the lock on the library holding `store`, or returns nil when another process has it.
    public static func acquire(_ store: RecordingStore) -> LibraryLock? {
        let base = store.root.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let fd = open(base.appendingPathComponent("library.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return LibraryLock(descriptor: fd)
    }

    deinit { close(descriptor) }
}
