import Foundation

/// What sync reads and writes in the library itself.
extension RecordingStore {
    /// Every recording whose `recording.json` can be read, newest first. Unlike ``all()`` it
    /// cleans nothing up.
    func readable() -> [Recording] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .compactMap(UUID.init(uuidString:)).compactMap(stored)
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// `transcript.json` as it is.
    func transcriptData(for id: UUID) -> Data? { try? Data(contentsOf: transcriptURL(for: id)) }

    /// A recording from another device. Made beside the library and moved in whole, so it is never
    /// found half there.
    func add(_ recording: Recording, transcript: Data) throws {
        let folder = folder(for: recording.id)
        if FileManager.default.fileExists(atPath: folder.path) {
            // Added before, but what comes after that failed.
            try transcript.write(to: folder.appendingPathComponent("transcript.json"), options: .atomic)
            return try encoder.encode(recording).write(to: folder.appendingPathComponent("recording.json"), options: .atomic)
        }
        let new = try syncFolder.newTemporary()
        defer { try? FileManager.default.removeItem(at: new) }
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)
        try transcript.write(to: new.appendingPathComponent("transcript.json"))
        try encoder.encode(recording).write(to: new.appendingPathComponent("recording.json"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: new, to: folder)
    }

    /// Its sound, copied from `file`; never over one that is there.
    func addSound(_ file: URL, for id: UUID) throws {
        let destination = folder(for: id).appendingPathComponent("audio.m4a")
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        let new = try syncFolder.newTemporary("m4a")
        defer { try? FileManager.default.removeItem(at: new) }
        try FileManager.default.copyItem(at: file, to: new)
        try FileManager.default.moveItem(at: new, to: destination)
    }

    /// Another version of the transcript that couldn't be merged: `transcript.other.json` in the
    /// recording's folder, or `transcript.other-2.json`, …
    func keepBeside(_ transcript: Transcript, for id: UUID) throws {
        let folder = folder(for: id)
        let data = Data(transcriptToJson(transcript: transcript).utf8)
        var url = folder.appendingPathComponent("transcript.other.json"), n = 2
        while let kept = try? Data(contentsOf: url) {
            if kept == data { return }
            url = folder.appendingPathComponent("transcript.other-\(n).json")
            n += 1
        }
        try data.write(to: url, options: .atomic)
    }

    /// Writes a recording and its transcript as changed by sync. The transcript goes first: only
    /// when both are there does the base follow, and else the same change comes again.
    public func saveSynced(_ recording: Recording, transcript: Transcript?) throws {
        if let transcript { try saveTranscript(transcript, for: recording.id) }
        guard try update(recording.id, { stored in
            SharedRecording(recording).write(to: &stored)
            stored.editedAt = recording.editedAt
        }) != nil else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// The 16 kHz audio the searches read. A recording from another device only has its compact
    /// sound: then it is made from that, unless there is too little room.
    public func analysisAudio(for recording: Recording, space: DiskSpace = .system) async throws -> RawAudioFile {
        let url = analysisURL(for: recording.id)
        if let audio = try? RawAudioFile(url: url) { return audio }
        let needed = Int64(recording.duration * 16_000 * 4)
        if let free = space.available(root), free < needed + LibrarySync.roomForSound { throw RecordingError.diskFull }
        // Whole or not at all: it is read by name from now on.
        let new = try syncFolder.newTemporary("f32")
        defer { try? FileManager.default.removeItem(at: new) }
        try await AudioDecoder.decode(audioURL(for: recording), to: new)
        if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.moveItem(at: new, to: url) }
        return try RawAudioFile(url: url)
    }
}
