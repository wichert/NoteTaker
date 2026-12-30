#if DEBUG
import CryptoKit
import Foundation
import SttKit

/// Tries sync on real devices without a tap (Debug builds only, `eval/cloud/devices.py`). With
/// `-SyncRun YES`, a `-LibraryFolder` of its own and test zones (`-ICloudZones`, `-SyncFolder`),
/// the app does what the files in `<library>/run/` say, one command each, in the order of their
/// names, and writes what changed to `run/log.jsonl`, with the time. Never in the person's library.
@MainActor final class SyncRun {
    struct Command: Decodable {
        var `do`: String
        /// "latest" when left out, or an id.
        var recording: String?
        var text: String?
        var number: Int?
        var on: Bool?
    }

    private struct Unknown: Error { let what: String }

    private let folder: URL
    private weak var model: AppModel?
    private var log: URL { folder.appendingPathComponent("log.jsonl") }
    private var last: NSDictionary = [:]
    /// Per recording: when its transcript was written, and what is in it.
    private var texts: [UUID: (Date, [String: Any])] = [:]

    init(library: URL, model: AppModel) {
        folder = library.appendingPathComponent("run", isDirectory: true)
        self.model = model
    }

    func start() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        note("start")
        Task { [weak self] in
            while let self, self.model != nil {
                for file in self.commands() { await self.run(file) }
                await self.look()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func commands() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func run(_ file: URL) async {
        // Not whole yet: in the next look.
        guard let model, let data = try? Data(contentsOf: file),
              let command = try? JSONDecoder().decode(Command.self, from: data) else { return }
        try? FileManager.default.removeItem(at: file)
        note("begin", ["do": command.do])
        do {
            try await perform(command, model)
            note("done", ["do": command.do])
        } catch {
            note("failed", ["do": command.do, "error": String(describing: error)])
        }
    }

    private func perform(_ c: Command, _ model: AppModel) async throws {
        func id() throws -> UUID {
            let found = c.recording.flatMap(UUID.init(uuidString:)).flatMap { model.recording($0) }
                ?? (c.recording == nil || c.recording == "latest" ? model.recordings.max { $0.createdAt < $1.createdAt } : nil)
            guard let found else { throw Unknown(what: c.recording ?? "no recording") }
            return found.id
        }
        switch c.do {
        case "sync": await model.setSync(on: c.on ?? true)
        case "context": await model.setSync(c.on ?? true, ofContext: model.contexts[0].id)
        case "merge":
            guard let same = model.sameContext else { throw Unknown(what: "no context with the same name") }
            model.mergeContexts(same)
        case "word": model.addWords([WordListTerm(text: c.text ?? "Zuidrand")], to: .context(model.contexts[0].id))
        case "now": await model.syncNow()
        // Not waited for: "stop" must be able to come during it.
        case "record": Task { await model.startRecording(); note("recording returned") }
        case "pause": model.pauseRecording()
        case "resume": model.resumeRecording()
        case "stop": await model.stopRecording()
        case "finish": model.finishInterrupted(try id())
        case "ok": model.otherRecorder = nil
        case "title": model.rename(try id(), to: c.text ?? "Overleg")
        case "speaker":
            _ = await model.renameSpeaker(try id(), speaker: UInt32(c.number ?? 1), to: c.text ?? "Anna")
        case "fix":
            let place = UInt32(c.number ?? 0), text = c.text ?? "Zuidrand"
            await model.applyFix(try id(), edit: Edit(first: place, count: 1, text: text, wrong: text, right: text))
        case "private": await model.setSync(!(c.on ?? true), ofRecording: try id())
        case "delete": await model.delete(try id())
        // Else the phone locks itself.
        case "screen": model.isMeasuringUnattended = c.on ?? true
        default: throw Unknown(what: c.do)
        }
    }

    // MARK: What there is to see

    func note(_ event: String, _ more: [String: Any] = [:]) {
        var line = more
        line["event"] = event
        line["t"] = (Date.now.timeIntervalSince1970 * 1000).rounded() / 1000
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        if let file = try? FileHandle(forWritingTo: log) {
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: data)
            try? file.close()
        } else {
            try? data.write(to: log)
        }
    }

    /// Only when something changed.
    private func look() async {
        guard let model else { return }
        let status = model.syncStatus
        var recordings: [[String: Any]] = []
        for r in model.recordings {
            var line: [String: Any] = [
                "id": r.id.uuidString, "title": r.title, "state": r.state.rawValue, "device": r.device?.name ?? "",
                "sound": !model.missingSound.contains(r.id), "copy": status.copies.contains(r.id),
                "sameTime": model.recordedAtTheSameTime(as: r).count,
            ]
            if let sync = r.sync { line["sync"] = sync }
            await line.merge(text(of: r.id, model)) { $1 }
            recordings.append(line)
        }
        var phase = "\(status.phase)"
        if case .upToDate = status.phase { phase = "upToDate" }
        var state: [String: Any] = [
            "phase": phase, "stopped": status.stopped?.rawValue ?? "", "key": status.key != nil,
            "unsent": status.unsent.count, "awaitingSound": status.awaitingSound.count,
            "nearbyDenied": model.localNetworkDenied, "refusedBy": model.otherRecorder ?? "",
            "contexts": model.contexts.map { ["name": $0.name, "sync": $0.sync == true, "words": $0.terms.map(\.text)] as [String: Any] },
            "recordings": recordings, "error": model.saveError ?? model.recordingError ?? "",
        ]
        if let active = model.active {
            state["active"] = [
                "id": active.id.uuidString, "paused": active.isPaused, "starting": active.isStarting,
                "stopping": active.isStopping, "also": active.alsoRecording ?? "",
                "minutes": Int(active.status.duration / 60),
            ] as [String: Any]
        }
        guard last != state as NSDictionary else { return }
        last = state as NSDictionary
        note("state", ["state": state])
    }

    /// As it is on disk. The same on two devices says that their texts are.
    private func text(of id: UUID, _ model: AppModel) async -> [String: Any] {
        let file = model.store.folder(for: id).appendingPathComponent("transcript.json")
        guard let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return [:] }
        if let known = texts[id], known.0 == written { return known.1 }
        guard let t = try? await model.store.transcript(for: id) else { return ["text": "unreadable"] }
        let words = t.segments.flatMap(\.sentences).flatMap { s in s.words.map { "\($0.text)|\($0.start)|\($0.edited)|\(s.speaker ?? 0)" } }
        let found: [String: Any] = [
            "text": SHA256.hash(data: Data(words.joined(separator: " ").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined(),
            "words": words.count, "edited": t.segments.flatMap(\.sentences).flatMap(\.words).filter(\.edited).map(\.text),
            "speakers": t.speakers.map { "\($0.id)=\($0.name ?? "")" }.sorted(),
        ]
        texts[id] = (written, found)
        return found
    }
}
#endif
