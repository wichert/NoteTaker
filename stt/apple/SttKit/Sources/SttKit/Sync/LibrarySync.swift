import CryptoKit
import Foundation

/// Keeps a library the same as the person's other devices', through a ``SyncTransport``
/// (ADR 0012). It compares what is on disk with what it last synced, so nothing is lost when the
/// app stops in between: the next ``run()`` finds the same differences.
///
/// The order matters, for a crash at any moment: what comes in is on disk before the base says
/// so, and the base before the cursor does.
public actor LibrarySync {
    private let store: RecordingStore
    private let transport: any SyncTransport
    private weak var library: (any SyncedLibrary)?
    private let device: UUID
    private let space: DiskSpace

    private var folder: SyncFolder { store.syncFolder }
    private var state: SyncState
    private var bases: [UUID: RecordingBase]
    private var status = SyncStatus()
    /// Each says whether it did everything, or left the rest to the one after it.
    private var running: Task<Bool, Never>?
    private var next: Task<Bool, Never>?
    /// The round made way for the one that waits: that does the rest.
    private var interrupted = false
    /// Goes up each time the person turns sync on or off: a round of before that stops.
    private var turn = 0
    private var turnOfRound = 0
    /// iCloud was full: until then nothing is sent that needs room.
    private var fullUntil: Date?
    /// What this round couldn't send because iCloud was full.
    private var heldBack = HeldBack()
    /// Sounds asked for on their own in this session, after they didn't come by themselves.
    private var askedForSound: Set<UUID> = []

    /// No sound is fetched, or made for a search, with less room than this.
    static let roomForSound: Int64 = DiskSpace.warnBelow
    /// How often a save is tried again when another device got there first.
    static let tries = 5
    /// How long after iCloud was full it is tried again.
    static let waitWhenFull: TimeInterval = 15 * 60

    public init(
        store: RecordingStore, transport: any SyncTransport, library: any SyncedLibrary, device: UUID,
        space: DiskSpace = .system
    ) {
        self.store = store
        self.transport = transport
        self.library = library
        self.device = device
        self.space = space
        let folder = store.syncFolder
        folder.emptyTemporary()
        var state = folder.state() ?? SyncState()
        // A restored backup, or an app that can now read what was too new: fetch everything again.
        if state.device != nil && state.device != device || (state.schema < SyncRecord.schema && !state.tooNew.isEmpty) {
            state.cursors = [:]
            state.tooNew = []
        }
        state.device = device
        state.schema = SyncRecord.schema
        self.state = state
        bases = folder.bases()
        status.stopped = state.stopped
        status.phase = state.isOn ? .busy(left: 0) : .off
        status.key = state.isOn ? state.key : nil
    }

    // MARK: On and off

    public var isOn: Bool { state.isOn }

    /// The person turned sync on or off on this device. Off only stops it here: what is in iCloud
    /// stays for the other devices.
    public func setOn(_ on: Bool) async throws {
        turn += 1
        state.isOn = on
        state.stopped = nil
        fullUntil = nil
        try folder.save(state)
        status = SyncStatus()
        status.phase = on ? .busy(left: 0) : .off
        status.key = on ? state.key : nil
        await report()
    }

    /// Before a person lets a context (with its recordings) or a recording sync: what another
    /// device took out of iCloud may be sent from here again.
    public func allow(context: UUID? = nil, recording: UUID? = nil) async throws {
        var recordings = Set([recording].compactMap(\.self))
        if let context, let library {
            let (all, contexts) = await (library.recordings, library.contexts)
            for r in all where r.sync == nil && RecordingStore.knownContext(of: r, in: contexts)?.id == context {
                recordings.insert(r.id)
            }
            if state.contexts[context.uuidString]?.isGone == true {
                state.contexts[context.uuidString]?.isGone = false
                state.contexts[context.uuidString]?.tag = nil
                try folder.save(state)
            }
        }
        for id in recordings where bases[id]?.isGone == true {
            bases[id]?.isGone = false
            bases[id]?.tag = nil
            bases[id]?.sound = .none
            try folder.save(bases[id]!, transcript: nil, for: id)
        }
    }

    // MARK: One round

    /// Fetches, merges and sends once, with everything saved before this call. A call while a
    /// round goes on waits for the one after it.
    ///
    /// Sending a whole library can take hours. So a round in which another one is waiting stops
    /// after the text or sound it is busy with, and the next one, which first fetches and takes
    /// out what became private, goes on with them. This returns when all of it is done.
    public func run() async {
        var isDone: Bool
        if let next {
            isDone = await next.value
        } else {
            let previous = running
            let task = Task {
                _ = await previous?.value
                self.begin()
                await self.round()
                return !self.interrupted
            }
            next = task
            isDone = await task.value
        }
        while !isDone, let after = next ?? running { isDone = await after.value }
    }

    private func begin() {
        running = next
        next = nil
        interrupted = false
        turnOfRound = turn
        heldBack = HeldBack()
    }

    private struct HeldBack: Equatable {
        var contexts = false
        var deletions = false
        var recordings = false
    }

    /// For tests: another round is waiting for this one.
    var isWaitedFor: Bool { next != nil }

    /// Whether to leave the rest to the round that is waiting.
    private func makesWay() -> Bool {
        if next != nil { interrupted = true }
        return next != nil
    }

    /// Turned off meanwhile: nothing more is sent or taken in. Also not when it is on again: that
    /// has a round of its own.
    private func checkIsOn() throws {
        if !state.isOn || turn != turnOfRound { throw CancellationError() }
    }

    private var isFull: Bool { fullUntil.map { $0 > .now } ?? false }

    /// Saves something that needs room, and says whether that was possible. A full iCloud only
    /// holds back what is sent: what comes in, and what is taken out, goes on.
    private func unlessFull(_ save: () async throws -> Void) async throws -> Bool {
        guard !isFull else { return false }
        do {
            try await save()
            return true
        } catch SyncError.full {
            fullUntil = Date(timeIntervalSinceNow: Self.waitWhenFull)
            return false
        }
    }

    private func round() async {
        guard state.isOn, let library, await library.canSync else { return await report() }
        status.retryAt = nil
        status.phase = .busy(left: status.unsent.count)
        await report()
        do {
            let account = try await transport.account()
            if let known = state.account, known != account { return try await stop(.otherAccount) }
            if state.account == nil {
                state.account = account
                try folder.save(state)
            }
            guard try await !isRenewed() else { return try await stop(.dataDeleted) }
            try await shareKey()
            try await fetchWhatWasSkipped()
            try await fetchMissingContexts()
            try await fetch(.library)
            try await fetchWaiting()
            try await settle()
            try await sendContextsAndDeletions()
            try await sendRecordings()
            // What was taken out may have made room.
            if heldBack.contexts || heldBack.deletions, !isFull { try await sendContextsAndDeletions() }
            // Something sent may have been taken out meanwhile.
            try await settle()
            if await mayHandleSound() {
                do {
                    try await fetch(.sound)
                    try await fetchMissingSounds()
                } catch is SoundsLater {
                    // A recording began, the disk filled up, or another round is waiting.
                }
            }
            try await sendSounds()
            status.phase = heldBack != HeldBack() ? .full : interrupted ? .busy(left: status.unsent.count) : .upToDate(.now)
        } catch SyncError.zoneGone {
            // The person deleted the app's data during this round.
            do { return try await stop(.dataDeleted) } catch { status.phase = .failed }
        } catch SyncError.signedOut {
            status.phase = .signedOut
        } catch SyncError.offline {
            status.phase = .offline
        } catch SyncError.full {
            status.phase = .full
        } catch SyncError.busy(let wait) {
            status.retryAt = Date(timeIntervalSinceNow: wait)
            status.phase = .offline
        } catch {
            if turn == turnOfRound {
                status.phase = .failed
            } else {
                // Off, or off and on again: then another round does it.
                _ = makesWay()
                status.phase = .busy(left: 0)
            }
        }
        await report()
    }

    private func report() async {
        // Turned off during a round: that stays.
        if !state.isOn { status.phase = .off }
        status.stopped = state.stopped
        status.needsUpdate = !state.tooNew.isEmpty
        status.key = state.isOn ? state.key : nil
        status.copies = Set(bases.filter { $0.value.tag != nil }.keys)
            .union(state.contexts.filter { $0.value.tag != nil }.compactMap { UUID(uuidString: $0.key) })
        status.awaitingSound = Set(bases.filter { $0.value.received && !hasSound($0.key) }.keys)
        status.receivedContexts = Set(state.contexts.filter { $0.value.received == true }.compactMap { UUID(uuidString: $0.key) })
        await library?.show(status)
    }

    /// iCloud's data is gone, or it is someone else's iCloud: nothing here is deleted, and nothing
    /// is sent until the person turns sync on again.
    private func stop(_ reason: SyncStatus.Stopped) async throws {
        folder.removeAllBases()
        for id in folder.deletions() { folder.forgetDeleted(id) }
        bases = [:]
        state = SyncState()
        state.device = device
        state.stopped = reason
        try folder.save(state)
        status = SyncStatus()
        await report()
    }

    private func mayHandleSound() async -> Bool {
        guard let library, await !library.isRecording else { return false }
        return (space.available(store.root) ?? .max) >= Self.roomForSound
    }

    private struct SoundsLater: Error {}

    private func hasSound(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: store.folder(for: id).appendingPathComponent("audio.m4a").path)
    }

    // MARK: Fetching

    /// Whether the app's data was deleted, and another device started anew. iCloud doesn't say
    /// so: it only finds the cursor too old, and then everything that isn't sent yet would look
    /// like taken out by a person. The key is what tells: it is the first thing that is saved, it
    /// makes the zones, and it never changes.
    private func isRenewed() async throws -> Bool {
        guard let key = state.key else { return false }
        return try await transport.record(.key)?.content != key
    }

    /// Both zones are made with the key, so one that isn't there was deleted.
    private func fetch(_ zone: SyncZone) async throws {
        do {
            try await fetchChanges(in: zone)
        } catch SyncError.cursorExpired {
            state.cursors[zone.rawValue] = nil
            try await fetchChanges(in: zone)
        }
        if zone == .library, let gone = state.unseen {
            // Everything was fetched anew: what wasn't there is gone.
            for id in gone { try await takeRemoved(id) }
            state.unseen = nil
            try folder.save(state)
        }
    }

    private var knownRecords: Set<SyncRecordID> {
        Set(bases.filter { $0.value.tag != nil }.map { SyncRecordID(.recording, $0.key) }
            + state.contexts.filter { $0.value.tag != nil }.map { SyncRecordID(kind: .context, name: $0.key) })
    }

    private func fetchChanges(in zone: SyncZone) async throws {
        if zone == .library, state.cursors[zone.rawValue] == nil { state.unseen = knownRecords }
        try await transport.changes(in: zone, since: state.cursors[zone.rawValue]) { [weak self] changes in
            guard let self else { throw CancellationError() }
            try await self.take(changes, in: zone)
        }
    }

    private func take(_ changes: SyncChanges, in zone: SyncZone) async throws {
        // Contexts first: a recording's own one is known then.
        for record in changes.changed where record.id.kind == .context {
            try checkIsOn()
            try await takeContext(record)
        }
        for record in changes.changed where record.id.kind != .context {
            try checkIsOn()
            switch record.id.kind {
            case .recording: try await takeRecording(record)
            case .sound:
                // Asked again for each: there may be many, and a recording may begin meanwhile.
                guard await mayHandleSound() else { throw SoundsLater() }
                if try await fetchSound(record.id), makesWay() { throw SoundsLater() }
            case .key:
                // Deleted and made anew since the round began.
                if record.content != state.key { throw SyncError.zoneGone }
            case .context: break
            }
        }
        for id in changes.removed {
            try checkIsOn()
            try await takeRemoved(id)
        }
        try checkIsOn()
        for record in changes.changed { state.unseen?.remove(record.id) }
        state.cursors[zone.rawValue] = changes.cursor
        try folder.save(state)
    }

    private func isTooNew(_ record: SyncRecord) -> Bool {
        if record.schema > SyncRecord.schema {
            state.tooNew.insert(record.id)
            return true
        }
        state.tooNew.remove(record.id)
        return false
    }

    /// Another device took it out of iCloud: it stays here, and isn't sent again (``settle()``).
    /// What this device took out itself comes by here too, but then the base has no tag any more.
    private func takeRemoved(_ id: SyncRecordID) async throws {
        state.tooNew.remove(id)
        switch id.kind {
        case .context:
            guard state.contexts[id.name]?.tag != nil else { return }
            state.contexts[id.name]?.isGone = true
            state.contexts[id.name]?.tag = nil
        case .recording:
            guard let recording = id.uuid, bases[recording]?.tag != nil else { return }
            // The other device can't have seen a sound that was on its way from here.
            try await transport.remove(SyncRecordID(.sound, recording))
            guard bases[recording] != nil else { return }
            bases[recording]?.isGone = true
            bases[recording]?.tag = nil
            bases[recording]?.sound = .none
            try folder.save(bases[recording]!, transcript: nil, for: recording)
        case .sound:
            // Gone, though the recording is still there: a deletion elsewhere that began with the
            // sound and was then beaten by an edit. Whoever has the sound sends it again.
            guard let recording = id.uuid, let base = bases[recording], base.tag != nil, base.sound == .there,
                  !base.received || hasSound(recording) else { return }
            bases[recording]?.sound = .none
            try folder.save(bases[recording]!, transcript: nil, for: recording)
        case .key: break
        }
    }

    // MARK: Contexts

    private func takeContext(_ record: SyncRecord) async throws {
        guard let library, let id = record.id.uuid, !isTooNew(record) else { return }
        let base = state.contexts[id.uuidString]
        guard base?.tag?.version != record.tag?.version || base?.tag == nil else { return }
        let mine = await library.contexts.first { $0.id == id }
        if record.isDeleted {
            if let mine, mine.sync != true {
                // Kept on this device by a person here: it isn't this one's end.
                state.contexts[id.uuidString]?.tag = nil
            } else if base?.tag != nil {
                state.contexts[id.uuidString]?.tag = record.tag
                state.contexts[id.uuidString]?.isDeleted = true
            } else if let mine {
                // A person here let it sync after that: it is sent again, over the deletion.
                var part = SharedContext(mine)
                part.name = "" // differs
                state.contexts[id.uuidString] = ContextBase(part: part, tag: record.tag, received: base?.received)
            }
            return
        }
        let content = try SyncFolder.decode(SyncContent<SharedContext>.self, from: record.content)
        // Kept on this device by a person here: what others do with it isn't taken in. A version
        // sent from here before that (its answer may not have come) is still to be taken out.
        if let mine, mine.sync != true {
            if content.editedBy == device {
                state.contexts[id.uuidString] = ContextBase(
                    part: content.part, editedAt: content.editedAt, tag: record.tag, received: base?.received)
            }
            return
        }
        let device = device, deleted = folder.deletions()
        // Deleted here, and that is still to be sent.
        if mine == nil, deleted.contains(record.id) {
            // It was kept here, and this version is another device's: nothing to take out.
            if folder.wasPrivate(record.id), base?.tag == nil, content.editedBy != device { return }
            state.contexts[id.uuidString] = ContextBase(
                part: content.part, editedAt: content.editedAt, tag: record.tag, received: base?.received)
            return
        }
        try await library.changeContexts { contexts in
            if let i = contexts.firstIndex(where: { $0.id == id }) {
                let mine = SharedContext(contexts[i])
                let prefer = Self.preferred(
                    mine: contexts[i].editedAt, device, theirs: content.editedAt, content.editedBy)
                SharedContext.merged(base: base?.part, mine: mine, theirs: content.part, prefer: prefer)
                    .write(to: &contexts[i])
                contexts[i].editedAt = Self.later(contexts[i].editedAt, content.editedAt)
            } else {
                var new = RecordingContext(id: id, name: content.part.name)
                content.part.write(to: &new)
                new.sync = true
                new.editedAt = content.editedAt
                contexts.append(new)
            }
            // Contexts merged into this one elsewhere go here too, unless they were kept here.
            for alias in content.part.aliases ?? [] {
                guard let other = contexts.firstIndex(where: { $0.id == alias && $0.sync == true && $0.id != id }) else { continue }
                let removed = contexts.remove(at: other)
                if let i = contexts.firstIndex(where: { $0.id == id }) { contexts[i].absorb(removed) }
            }
        }
        state.contexts[id.uuidString] = ContextBase(
            part: content.part, editedAt: content.editedAt, tag: record.tag, received: base == nil ? true : base?.received)
    }

    /// Twice, if a deletion made room for what didn't fit before it.
    private func sendContextsAndDeletions() async throws {
        for _ in 0..<2 {
            heldBack.contexts = false
            heldBack.deletions = false
            try await sendContexts()
            try await sendDeletions()
            guard heldBack.contexts || heldBack.deletions, !isFull else { return }
        }
    }

    private func sendContexts() async throws {
        guard let library else { return }
        for context in await library.contexts {
            try checkIsOn()
            let name = context.id.uuidString
            if context.sync == true {
                if try await !unlessFull({ try await sendContext(context.id) }) { heldBack.contexts = true }
            } else if state.contexts[name]?.tag != nil {
                try await transport.remove(SyncRecordID(.context, context.id))
                state.contexts[name]?.tag = nil
                try folder.save(state)
            }
        }
    }

    private func sendContext(_ id: UUID) async throws {
        let record = SyncRecordID(.context, id), name = id.uuidString
        for _ in 0..<Self.tries {
            guard let library, state.isOn, !state.tooNew.contains(record), state.contexts[name]?.isGone != true,
                  state.contexts[name]?.isDeleted != true else { return }
            await library.saved()
            let base = state.contexts[name]
            func isSent(_ context: RecordingContext?) -> Bool {
                guard let context, context.sync == true else { return true }
                return base?.tag != nil && base?.part == SharedContext(context)
            }
            guard await !isSent(library.contexts.first { $0.id == id }) else { return }
            // An earlier save may have failed: the base must not get ahead of what is on disk.
            try await library.changeContexts { _ in }
            guard let context = await library.contexts.first(where: { $0.id == id }), !isSent(context) else { return }
            let part = SharedContext(context)
            let content = SyncContent(part: part, editedAt: context.editedAt, editedBy: device)
            do {
                let tag = try await transport.save(
                    SyncRecord(id: record, content: SyncFolder.encode(content), tag: base?.tag))
                state.contexts[name] = ContextBase(
                    part: part, editedAt: context.editedAt, tag: tag, received: base?.received)
                return try folder.save(state)
            } catch SyncError.changed {
                if let theirs = try await transport.record(record) {
                    try await takeContext(theirs)
                    try folder.save(state)
                }
            } catch SyncError.gone {
                try await takeRemoved(record)
                return try folder.save(state)
            }
        }
    }

    // MARK: Recordings

    /// Whether a recording syncs: its own setting, else its context's. Nil when that context isn't
    /// here, so nobody knows; then nothing is sent and nothing is taken out.
    public static func syncs(_ r: Recording, in contexts: [RecordingContext]) -> Bool? {
        r.sync ?? RecordingStore.knownContext(of: r, in: contexts).map { $0.sync == true }
    }

    private func takeRecording(_ record: SyncRecord) async throws {
        guard let library, let id = record.id.uuid, !isTooNew(record) else { return }
        let base = bases[id]
        if let tag = base?.tag, tag.version == record.tag?.version { return }
        let mine = await library.recordings.first { $0.id == id }
        if record.isDeleted { return try await takeDeleted(id, base: base, mine: mine, tag: record.tag) }

        let content = try SyncFolder.decode(SyncContent<SharedRecording>.self, from: record.content)
        guard let file = record.file, let data = try? Data(contentsOf: file) else { throw SyncError.failed("no transcript") }
        let theirs = try transcriptFromJson(json: String(decoding: data, as: UTF8.self))
        // Without a base (the app ended before that was written) the files say where it came from.
        let received = base?.received ?? (mine.map(cameFromElsewhere) ?? true)
        var new = RecordingBase(
            part: content.part, editedAt: content.editedAt, tag: record.tag, received: received,
            sound: base?.sound ?? (received ? .there : .none), transcript: SyncFolder.digest(data))

        guard let mine else {
            if folder.deletions().contains(record.id) {
                // It was kept here, and this version is another device's: nothing to take out.
                if folder.wasPrivate(record.id), base?.tag == nil, content.editedBy != device { return }
                // Deleted here, and that is still to be sent. A person's edit elsewhere beats it,
                // unless it was kept on this device: then it only goes from iCloud.
                if content.editedBy == device || content.editedAt == base?.editedAt || folder.wasPrivate(record.id) {
                    guard var base else { return try keep(new, transcript: data, for: id) }
                    base.tag = record.tag
                    return try keep(base, transcript: nil, for: id)
                }
                folder.forgetDeleted(record.id)
                new.received = true
            }
            let recording = content.part.recording(id: id, editedAt: content.editedAt)
            let contexts = await library.contexts
            guard Self.syncs(recording, in: contexts) != false else {
                // In a context a person keeps on this device. Taken in, it would be taken out of
                // iCloud for the others too.
                if let context = RecordingStore.knownContext(of: recording, in: contexts) { state.skipped.insert(context.id) }
                return
            }
            try await store.add(recording, transcript: data)
            new.same = new.transcript
            new.sound = .there
            new.received = true
            try keep(new, transcript: data, for: id)
            await library.added(recording)
            return
        }
        // Kept on this device by a person here: what others do with it isn't taken in.
        guard mine.state == .ready, mine.isDamaged != true else { return }
        guard await Self.syncs(mine, in: library.contexts) != false else {
            // A version sent from here before that (its answer may not have come) is still to be
            // taken out.
            if content.editedBy == device { try keep(new, transcript: data, for: id) }
            return
        }
        let old = base.flatMap { folder.transcript(of: $0, for: id) }
        try await keepWhatCannotBeMerged(id, base: old, theirs: theirs, content: content)
        let device = device, part = base?.part
        let done: Bool? = try await library.changeRecording(id) { recording, transcript in
            let prefer = Self.preferred(mine: recording.editedAt, device, theirs: content.editedAt, content.editedBy)
            let unsent = base?.isEdited(at: recording.editedAt) ?? (recording.editedAt != nil)
            SharedRecording.merged(base: part, mine: SharedRecording(recording), theirs: content.part, prefer: prefer)
                .write(to: &recording)
            if transcript != theirs {
                if let old {
                    transcript = transcriptMerge(base: old, mine: transcript, theirs: theirs, prefer: prefer)
                } else if prefer == .theirs {
                    transcript = theirs
                }
            }
            let last = Self.later(recording.editedAt, content.editedAt)
            // With an edit from here in it that nobody has seen, it is a version of its own: else a
            // deletion elsewhere would take it for the one it knew, and win.
            let isNew = unsent && last == content.editedAt
                && (transcript != theirs || SharedRecording(recording) != content.part)
            recording.editedAt = isNew ? last?.addingTimeInterval(1) : last
            return true
        }
        guard done != nil else {
            // Someone is editing it here: fetched again in a next round.
            state.waiting.insert(id)
            return
        }
        state.waiting.remove(id)
        // Moved elsewhere to a context that a person keeps on this device: from here on it is
        // private here, and stays in iCloud for the others.
        if let now = await library.recordings.first(where: { $0.id == id }),
           await Self.syncs(now, in: library.contexts) == false {
            new.tag = nil
            new.sound = .none
        }
        try keep(new, transcript: data, for: id)
    }

    /// Its sound is only the compact copy (or not here yet), and another device made it.
    private func cameFromElsewhere(_ r: Recording) -> Bool {
        r.device?.id != device && !FileManager.default.fileExists(atPath: store.analysisURL(for: r.id).path)
    }

    /// Two versions that share no base, or were transcribed apart, can't be merged by word: the
    /// one that isn't taken stays beside it as a file. A text here that can't be read is left alone:
    /// the change then waits (``AppModel`` won't change it), and the round goes on.
    private func keepWhatCannotBeMerged(
        _ id: UUID, base: Transcript?, theirs: Transcript, content: SyncContent<SharedRecording>
    ) async throws {
        guard let mine = try? await store.transcript(for: id), mine != theirs, mine != base, theirs != base else { return }
        if let base, base.hasSameSegments(as: mine), base.hasSameSegments(as: theirs) { return }
        let edited = await store.stored(id)?.editedAt
        let prefer = Self.preferred(mine: edited, device, theirs: content.editedAt, content.editedBy)
        try await store.keepBeside(prefer == .mine ? theirs : mine, for: id)
    }

    private func takeDeleted(_ id: UUID, base: RecordingBase?, mine: Recording?, tag: SyncTag?) async throws {
        guard let library else { return }
        let record = SyncRecordID(.recording, id)
        // Whoever deleted it can't have seen a sound that was on its way from here, and this
        // device's own deletion may have stopped halfway.
        if base?.tag != nil || folder.deletions().contains(record) {
            try await transport.remove(SyncRecordID(.sound, id))
        }
        guard let mine else {
            folder.removeBase(of: id)
            bases[id] = nil
            folder.forgetDeleted(record)
            return
        }
        guard await Self.syncs(mine, in: library.contexts) != false else {
            if var base, base.tag != nil {
                base.tag = nil
                base.sound = .none
                try keep(base, transcript: nil, for: id)
            }
            return
        }
        guard var base else {
            // The same recording, but never synced here (a copied library): not this one's end.
            var here = RecordingBase(part: SharedRecording(mine), transcript: "")
            here.isGone = true
            return try keep(here, transcript: nil, for: id)
        }
        await library.saved()
        let edited = await store.stored(id)?.editedAt
        if base.tag == nil || base.isEdited(at: edited) {
            // A person's edit that wasn't synced beats the deletion, and so does a person who kept
            // it on this device and lets it sync now: it is sent again, whole.
            base.tag = tag
            base.part.title = "" // differs, whatever was edited
            base.same = nil
            base.sound = .none
            return try keep(base, transcript: nil, for: id)
        }
        guard try await library.removeDeletedElsewhere(id) else {
            state.waiting.insert(id)
            return
        }
        folder.removeBase(of: id)
        bases[id] = nil
    }

    private func keep(_ base: RecordingBase, transcript: Data?, for id: UUID) throws {
        try folder.save(base, transcript: transcript, for: id)
        bases[id] = base
    }

    /// Changes that had to wait for a person, or for a recording to be readable.
    private func fetchWaiting() async throws {
        for id in state.waiting {
            try checkIsOn()
            guard bases[id] != nil, let record = try await transport.record(SyncRecordID(.recording, id)) else {
                state.waiting.remove(id)
                continue
            }
            defer { remove(record.file) }
            // The same version again: it isn't in yet.
            state.waiting.remove(id)
            try await takeRecording(record)
        }
        try folder.save(state)
    }

    /// A recording is passed over while its context is kept on this device; once that syncs
    /// here, everything is looked at again.
    private func fetchWhatWasSkipped() async throws {
        guard let library, !state.skipped.isEmpty else { return }
        let syncing = await library.contexts.filter { $0.sync == true && state.skipped.contains($0.id) }.map(\.id)
        guard !syncing.isEmpty else { return }
        state.skipped.subtract(syncing)
        state.cursors[SyncZone.library.rawValue] = nil
        try folder.save(state)
    }

    /// A context that was synced here and isn't in the library any more, though nobody deleted it
    /// (`contexts.json` was damaged): iCloud won't tell of it by itself, since it hasn't changed.
    private func fetchMissingContexts() async throws {
        guard let library else { return }
        let here = await library.contexts, deleted = folder.deletions()
        for (name, base) in state.contexts where base.tag != nil && !base.isGone && base.isDeleted != true {
            guard let id = UUID(uuidString: name), RecordingStore.context(id, in: here) == nil,
                  !deleted.contains(SyncRecordID(.context, id)),
                  let record = try await transport.record(SyncRecordID(.context, id)) else { continue }
            state.contexts[name] = nil
            try await takeContext(record)
            try folder.save(state)
        }
    }

    /// What another device took out of iCloud stays here only from now on; and a context deleted
    /// there goes, if nothing is left in it. Each is settled once: what a person here chooses
    /// after that counts.
    private func settle() async throws {
        guard let library else { return }
        let goneContexts = Set(state.contexts.filter { $0.value.isGone }.compactMap { UUID(uuidString: $0.key) })
        let deleted = Set(state.contexts.filter { $0.value.isDeleted == true }.compactMap { UUID(uuidString: $0.key) })
        let (recordings, contexts) = await (library.recordings, library.contexts)
        let inUse = Set(recordings.compactMap { RecordingStore.knownContext(of: $0, in: contexts)?.id })
        let remove = deleted.subtracting(inUse)
        let stayHere = goneContexts.union(deleted.intersection(inUse))
        // Also when they are so already: that may not have been saved.
        if !remove.isEmpty || !stayHere.isEmpty {
            try await library.changeContexts { contexts in
                for i in contexts.indices where stayHere.contains(contexts[i].id) || remove.contains(contexts[i].id) {
                    contexts[i].sync = false
                }
                // There is always one context.
                let left = contexts.filter { !remove.contains($0.id) }
                contexts = left.isEmpty ? Array(contexts.prefix(1)) : left
            }
        }
        for id in deleted {
            if remove.contains(id) {
                state.contexts[id.uuidString] = nil
            } else {
                state.contexts[id.uuidString]?.isDeleted = nil
                state.contexts[id.uuidString]?.tag = nil
            }
        }
        for id in goneContexts { state.contexts[id.uuidString]?.isGone = false }
        if !deleted.isEmpty || !goneContexts.isEmpty { try folder.save(state) }
        for r in recordings where bases[r.id]?.isGone == true && r.state == .ready {
            guard let syncs = await Self.syncs(r, in: library.contexts) else { continue }
            if syncs || r.sync == false {
                // Nil: someone is editing it. In a next round then.
                guard try await library.changeRecording(r.id, { recording, _ in recording.sync = false }) != nil
                else { continue }
            }
            guard var base = bases[r.id], base.isGone else { continue }
            base.isGone = false
            try keep(base, transcript: nil, for: r.id)
        }
    }

    private func sendDeletions() async throws {
        // Contexts last: another device that sees a context's deletion before those of its
        // recordings would keep them all.
        let notes = folder.deletions()
        for id in notes.filter({ $0.kind != .context }) + notes.filter({ $0.kind == .context }) {
            try checkIsOn()
            switch id.kind {
            case .context:
                if let base = state.contexts[id.name], base.tag != nil {
                    if folder.wasPrivate(id) {
                        try await transport.remove(id)
                    } else {
                        // It may have been merged into one that couldn't be sent, or have a
                        // recording whose deletion couldn't be: the others need that first.
                        guard !heldBack.contexts, !heldBack.deletions else {
                            heldBack.deletions = true
                            continue
                        }
                        guard try await unlessFull({ try await saveDeleted(id, tag: base.tag) }) else {
                            heldBack.deletions = true
                            continue
                        }
                    }
                }
                state.contexts[id.name] = nil
                try folder.save(state)
                folder.forgetDeleted(id)
            case .recording:
                guard let recording = id.uuid else { continue }
                if let base = bases[recording], base.tag != nil {
                    if folder.wasPrivate(id) {
                        // It goes from iCloud, and the others keep theirs.
                        try await transport.remove(SyncRecordID(.sound, recording))
                        try await transport.remove(id)
                    } else {
                        // Also when it is full: this makes room.
                        do {
                            guard try await delete(recording, base: base) else { continue }
                        } catch SyncError.full {
                            fullUntil = Date(timeIntervalSinceNow: Self.waitWhenFull)
                            heldBack.deletions = true
                            continue
                        }
                    }
                    fullUntil = nil
                }
                folder.removeBase(of: recording)
                bases[recording] = nil
                folder.forgetDeleted(id)
            case .key, .sound: folder.forgetDeleted(id)
            }
        }
    }

    /// False when a person's edit elsewhere brought it back.
    private func delete(_ id: UUID, base: RecordingBase) async throws -> Bool {
        let record = SyncRecordID(.recording, id)
        var tag = base.tag, madeRoom = false
        for _ in 0..<Self.tries {
            do {
                _ = try await transport.save(SyncRecord(id: record, isDeleted: true, tag: tag))
                break
            } catch SyncError.gone {
                break
            } catch SyncError.full where !madeRoom {
                // Even the mark doesn't fit. The sound takes the most room, and goes too, unless
                // an edit elsewhere brings the recording back. (If that comes later, whoever has
                // the sound sends it again: ``takeRemoved(_:)``.)
                let theirs = try await transport.record(record)
                remove(theirs?.file)
                if theirs?.tag?.version == tag?.version { try await transport.remove(SyncRecordID(.sound, id)) }
                madeRoom = true
            } catch SyncError.changed {
                guard let theirs = try await transport.record(record) else { break }
                defer { remove(theirs.file) }
                if theirs.isDeleted { break }
                try await takeRecording(theirs)
                if !folder.deletions().contains(record) { return false }
                tag = theirs.tag
            }
        }
        try await transport.remove(SyncRecordID(.sound, id))
        return true
    }

    private func saveDeleted(_ id: SyncRecordID, tag: SyncTag?) async throws {
        var tag = tag
        for _ in 0..<Self.tries {
            do {
                _ = try await transport.save(SyncRecord(id: id, isDeleted: true, tag: tag))
                return
            } catch SyncError.gone {
                return
            } catch SyncError.changed {
                guard let theirs = try await transport.record(id), !theirs.isDeleted else { return }
                tag = theirs.tag
            }
        }
    }

    private func sendRecordings() async throws {
        guard let library else { return }
        await library.saved()
        let contexts = await library.contexts
        var send: [UUID] = []
        for r in await store.readable() where r.state == .ready {
            try checkIsOn()
            switch Self.syncs(r, in: contexts) {
            case true: if await isShownToSync(r.id), try await hasChanged(r, in: contexts) { send.append(r.id) }
            case false:
                if bases[r.id]?.tag != nil {
                    try await takeOut(r.id)
                    fullUntil = nil
                }
            default: break
            }
        }
        // The newest first: that is the one someone waits for.
        status.unsent = Set(send)
        for id in send {
            try checkIsOn()
            guard !isFull else {
                heldBack.recordings = true
                break
            }
            status.phase = .busy(left: status.unsent.count)
            await report()
            guard try await unlessFull({ try await sendRecording(id) }) else {
                heldBack.recordings = true
                break
            }
            status.unsent.remove(id)
            if !status.unsent.isEmpty, makesWay() { break }
        }
    }

    /// What is sent is what is on disk, but only if the screen says that it syncs too: a person's
    /// choice to keep it here may not have been saved.
    private func isShownToSync(_ id: UUID) async -> Bool {
        guard let library, let shown = await library.recordings.first(where: { $0.id == id }) else { return false }
        return await Self.syncs(shown, in: library.contexts) == true
    }

    private func mayBeSent(_ id: UUID) -> Bool {
        bases[id]?.isGone != true && !state.tooNew.contains(SyncRecordID(.recording, id)) && !state.waiting.contains(id)
    }

    /// Compares with the base; the transcript is only read when its file isn't the one compared
    /// before.
    private func hasChanged(_ r: Recording, in contexts: [RecordingContext]) async throws -> Bool {
        guard mayBeSent(r.id) else { return false }
        guard var base = bases[r.id], base.tag != nil else { return await store.transcriptData(for: r.id) != nil }
        if base.part != part(of: r, in: contexts) { return true }
        guard let data = await store.transcriptData(for: r.id) else { return false }
        let digest = SyncFolder.digest(data)
        if digest == base.same, !base.isEdited(at: r.editedAt) { return false }
        guard let mine = try? await store.transcript(for: r.id) else { return false }
        guard mine.shared(of: r, in: contexts) == folder.transcript(of: base, for: r.id) else { return true }
        base.same = digest
        base.sameAt = r.editedAt
        try keep(base, transcript: nil, for: r.id)
        return false
    }

    /// A context merged into another is sent as that one.
    private func part(of r: Recording, in contexts: [RecordingContext]) -> SharedRecording {
        var part = SharedRecording(r)
        if let context = RecordingStore.knownContext(of: r, in: contexts) { part.contextId = context.id }
        return part
    }

    private func sendRecording(_ id: UUID) async throws {
        for _ in 0..<Self.tries {
            guard let library, state.isOn, mayBeSent(id) else { return }
            await library.saved()
            let contexts = await library.contexts
            // What is on disk, never what is only shown: the base must not get ahead of it.
            guard let r = await store.stored(id), r.state == .ready, Self.syncs(r, in: contexts) == true,
                  await isShownToSync(id),
                  let stored = await store.transcriptData(for: id), let transcript = try? await store.transcript(for: id)
            else { return }
            let base = bases[id]
            let part = part(of: r, in: contexts)
            let data = Data(transcriptToJson(transcript: transcript.shared(of: r, in: contexts)).utf8)
            let file = try folder.newTemporary("json")
            try data.write(to: file)
            defer { remove(file) }
            let record = SyncRecordID(.recording, id)
            do {
                let content = SyncContent(part: part, editedAt: r.editedAt, editedBy: device)
                let tag = try await transport.save(
                    SyncRecord(id: record, content: SyncFolder.encode(content), file: file, tag: base?.tag))
                return try keep(
                    RecordingBase(
                        part: part, editedAt: r.editedAt, tag: tag, received: base?.received ?? cameFromElsewhere(r),
                        sound: base?.sound ?? .none, transcript: SyncFolder.digest(data), same: SyncFolder.digest(stored)),
                    transcript: data, for: id)
            } catch SyncError.changed {
                guard let theirs = try await transport.record(record) else { continue }
                defer { remove(theirs.file) }
                try await takeRecording(theirs)
            } catch SyncError.gone {
                return try await takeRemoved(record)
            }
        }
    }

    /// The person keeps it on this device from now on. The base stays, without a tag: if they let
    /// it sync again, it is sent, and merged with what may be there by then.
    private func takeOut(_ id: UUID) async throws {
        // As it is now: the person may just have let it sync again.
        guard let library, let r = await store.stored(id), await Self.syncs(r, in: library.contexts) == false else { return }
        try await transport.remove(SyncRecordID(.sound, id))
        try await transport.remove(SyncRecordID(.recording, id))
        guard var base = bases[id] else { return }
        base.tag = nil
        base.sound = .none
        try keep(base, transcript: nil, for: id)
    }

    private func remove(_ file: URL?) {
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Sound

    private func sendSounds() async throws {
        guard let library else { return }
        let recordings = await store.readable().filter { r in
            // Not one that waits for a person who is editing it: it may be deleted elsewhere.
            r.state == .ready && mayBeSent(r.id) && bases[r.id].map { $0.tag != nil && $0.sound == .none } == true
        }
        status.unsent.formUnion(recordings.map(\.id))
        for r in recordings {
            try checkIsOn()
            // Before a compact copy is made for nothing.
            guard !isFull else {
                heldBack.recordings = true
                break
            }
            // Still to be sent, and to be synced: a person may have changed that meanwhile.
            guard state.isOn, let now = await store.stored(r.id), await Self.syncs(now, in: library.contexts) == true,
                  await isShownToSync(r.id), let base = bases[r.id], base.tag != nil else {
                status.unsent.remove(r.id)
                continue
            }
            status.phase = .busy(left: status.unsent.count)
            await report()
            // An import keeps its own file, whatever that is called; a compact copy is made of it.
            let isCompact = r.originalFileName.isEmpty || base.received
            let mayMake = isCompact ? true : await mayHandleSound()
            guard mayMake, let file = try await compactSound(of: r, isCompact: isCompact) else { continue }
            defer { if !isCompact { remove(file) } }
            let isSent = try await unlessFull {
                do {
                    _ = try await transport.save(SyncRecord(id: SyncRecordID(.sound, r.id), file: file))
                } catch SyncError.changed {
                    // There already.
                }
            }
            guard isSent else {
                heldBack.recordings = true
                break
            }
            // Taken out of iCloud while the sound was on its way, here or by another device: it
            // must not stay behind. (If this fails, the removal is still to come in here, and
            // then it goes: ``takeRemoved(_:)``, ``takeDeleted(_:base:mine:tag:)``.)
            let there = try await transport.record(SyncRecordID(.recording, r.id))
            remove(there?.file)
            guard bases[r.id]?.tag != nil, there?.isDeleted == false else {
                try await transport.remove(SyncRecordID(.sound, r.id))
                status.unsent.remove(r.id)
                continue
            }
            bases[r.id]?.sound = .there
            try folder.save(bases[r.id]!, transcript: nil, for: r.id)
            status.unsent.remove(r.id)
            if !status.unsent.isEmpty, makesWay() { break }
        }
    }

    private func compactSound(of r: Recording, isCompact: Bool) async throws -> URL? {
        if isCompact {
            let file = store.audioURL(for: r)
            return FileManager.default.fileExists(atPath: file.path) ? file : nil
        }
        guard let audio = try? RawAudioFile(url: store.analysisURL(for: r.id)) else { return nil }
        let file = try folder.newTemporary("m4a")
        try AudioEncoder.encodeAAC(audio, to: file)
        return file
    }

    /// Only one that is missing here: most of the changes are the sounds this device sent. Says
    /// whether it was fetched.
    private func fetchSound(_ record: SyncRecordID) async throws -> Bool {
        guard let id = record.uuid, bases[id]?.received == true, !hasSound(id), await store.stored(id) != nil,
              let sound = try await transport.record(record), let file = sound.file else { return false }
        defer { remove(file) }
        guard !sound.isDeleted, await store.stored(id) != nil else { return false }
        try await store.addSound(file, for: id)
        await library?.soundArrived(for: id)
        return true
    }

    /// Sounds that should have come by now: asked for one by one, once per session or when the
    /// person asks (``fetchSounds()``).
    private func fetchMissingSounds() async throws {
        for (id, base) in bases where base.received && base.tag != nil && !hasSound(id) && !askedForSound.contains(id) {
            try checkIsOn()
            guard await mayHandleSound() else { return }
            let isFetched = try await fetchSound(SyncRecordID(.sound, id))
            askedForSound.insert(id)
            if isFetched, makesWay() { return }
        }
    }

    /// "Opnieuw" at a recording whose sound didn't come.
    public func fetchSounds() async {
        askedForSound = []
        await run()
    }

    // MARK: The shared key

    /// Before anything else is fetched or sent, so whatever this device remembers of iCloud
    /// belongs to a key it knows (``isRenewed()``).
    private func shareKey() async throws {
        guard state.key == nil else { return }
        if let known = try await transport.record(.key) {
            state.key = known.content
        } else {
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            do {
                _ = try await transport.save(SyncRecord(id: .key, content: key))
                state.key = key
            } catch SyncError.changed {
                // Another device was first: its key counts.
                state.key = try await transport.record(.key)?.content
            }
        }
        guard state.key != nil else { throw SyncError.zoneGone }
        try folder.save(state)
    }

    // MARK: Who was last

    static func preferred(mine: Date?, _ me: UUID, theirs: Date?, _ them: UUID?) -> MergeSide {
        let mine = mine ?? .distantPast, theirs = theirs ?? .distantPast
        if mine != theirs { return mine > theirs ? .mine : .theirs }
        return me.uuidString > (them?.uuidString ?? "") ? .mine : .theirs
    }

    static func later(_ a: Date?, _ b: Date?) -> Date? {
        [a, b].compactMap(\.self).max()
    }
}

extension RecordingContext {
    /// Takes in a context that is the same one: its words, and its id as another name.
    public mutating func absorb(_ other: RecordingContext) {
        terms = WordListTerm.merged([terms, other.terms])
        dismissed += other.dismissed.filter { !dismissed.contains($0) }
        let names = [other.id] + (other.aliases ?? [])
        aliases = (aliases ?? []) + names.filter { aliases?.contains($0) != true && $0 != id }
    }
}
