import Foundation
import SttKit
#if os(iOS)
import UIKit
#endif

extension NearbyRecorder {
    /// Whether this other recorder goes on, and the one that began at `began` stops: it is past
    /// its own first look, or, of two that start together, it has the lower id. That it is past it
    /// can reach the others some seconds late, so a start long enough before counts too; long,
    /// since two clocks differ, and then both would stop.
    func goesOn(asSeenFrom began: Date, by id: UUID) -> Bool {
        isSettled || began.timeIntervalSince(startedAt) > 4 || device.id.uuidString < id.uuidString
    }
}

/// What the screens need to know of sync, without how far it is (``AppModel/syncOutline``).
struct SyncOutline: Equatable {
    var isOn: Bool
    var stopped: SyncStatus.Stopped?
    var copies: Set<UUID>
    var unsent: Set<UUID>
    /// Of those, what is being sent now.
    var sending: Set<UUID>
    var receivedContexts: Set<UUID>

    init(_ status: SyncStatus) {
        isOn = status.isOn
        stopped = status.stopped
        copies = status.copies
        unsent = status.unsent
        if case .busy = status.phase { sending = status.unsent } else { sending = [] }
        receivedContexts = status.receivedContexts
    }
}

/// Sync with the person's other devices (ADR 0012). SttKit's `LibrarySync` decides what is sent
/// and how what comes in is merged; here it is shown, saved in the order of the other changes,
/// and started at the right moments. Without a transport (a build without iCloud) nothing of it
/// is there.
extension AppModel: SyncedLibrary {
    /// Whether this build and library can sync at all: else the settings for it aren't shown.
    public var offersSync: Bool { transport != nil && contextsWritable }

    public nonisolated static var systemDeviceName: String {
        #if os(iOS)
        // "iPhone", unless Apple allows the app the name the person gave it.
        MainActor.assumeIsolated { UIDevice.current.name }
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    /// Once the library is read.
    func startSync() {
        missingSound = Set(recordings.filter(lacksSound).map(\.id))
        guard let transport, contextsWritable, let device else { return }
        let sync = LibrarySync(store: store, transport: transport, library: self, device: device.id, space: space)
        self.sync = sync
        Task {
            if await sync.isOn { syncStatus.phase = .busy(left: 0) }
            await sync.run()
        }
        keepSyncing()
        // Someone signed in or out of iCloud: the next round sees who it is.
        accountChanges = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: CloudTransport.accountChanged).map({ _ in }) {
                self?.syncSoon()
            }
        }
        searchReceived()
    }

    // MARK: When

    /// After a change here. Not sooner than iCloud allows.
    func syncSoon() {
        guard let sync, syncStatus.isOn, syncDelay == nil else { return }
        let wait = max(syncAfterChange, .seconds(syncStatus.retryAt?.timeIntervalSinceNow ?? 0))
        syncDelay = Task { [weak self] in
            try? await Task.sleep(for: wait)
            self?.syncDelay = nil
            guard !Task.isCancelled else { return }
            await self?.saved()
            await sync.run()
        }
    }

    /// Fetches and sends now, and returns when that is done (or didn't work).
    public func syncNow() async {
        guard let sync, syncStatus.isOn, (syncStatus.retryAt ?? .distantPast) <= .now else { return }
        await saved()
        await sync.run()
    }

    /// iOS: the app came to the front, or left it. On the Mac it is in use as long as it is open.
    public func inUse(_ on: Bool) {
        #if DEBUG
        syncRun?.note(on ? "front" : "back")
        #endif
        if on {
            Task { await syncNow() }
            keepSyncing()
        } else {
            syncTimer?.cancel()
            syncTimer = nil
        }
    }

    /// Whether iCloud should tell this device of changes: the app then registers for its silent
    /// notifications. They are a bonus, next to asking every few minutes.
    public var wantsPushes: Bool { syncOutline.isOn && transport is CloudTransport }

    /// iCloud says that something changed. Returns once that was fetched, or after `limit`: iOS
    /// gives an app in the background half a minute. False when there was nothing to do; also when
    /// iOS started the app for this without a window: then it's fetched when a person opens it.
    @discardableResult
    public func changesArrived(within limit: Duration = .seconds(25)) async -> Bool {
        #if DEBUG
        syncRun?.note("push")
        #endif
        guard sync != nil, syncOutline.isOn else { return false }
        let (done, finish) = AsyncStream.makeStream(of: Never.self)
        Task {
            await syncNow()
            finish.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            finish.finish()
        }
        for await _ in done {}
        timer.cancel()
        return true
    }

    private func keepSyncing() {
        guard sync != nil else { return }
        syncTimer?.cancel()
        let every = syncEvery
        syncTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: every)
                guard !Task.isCancelled, let self else { return }
                // Not waited for: sending a library can take hours, and makes way for this.
                Task { await self.syncNow() }
            }
        }
    }

    /// iOS lets the app go on for as long as `job` lasts: also to send what was just finished.
    func syncBeforeEnding(_ job: (any BackgroundJob)?, success: Bool, for id: UUID) async {
        if success, job != nil, let r = recording(id), syncs(r) {
            job?.update(subtitle: String(localized: "Synchroniseren…", bundle: .module), progress: nil)
            await syncNow()
        }
        job?.end(success: success)
    }

    // MARK: Choices

    /// Whether a recording syncs: its own setting, else its context's.
    public func syncs(_ r: Recording) -> Bool { LibrarySync.syncs(r, in: contexts) == true }

    func isPrivateInSyncedContext(_ r: Recording) -> Bool {
        RecordingStore.knownContext(of: r, in: contexts)?.sync == true && !syncs(r)
    }

    /// "Synchroniseren via iCloud" in the settings. On also asks the system to see devices nearby,
    /// here and not at the start of a meeting.
    public func setSync(on: Bool) async {
        guard let sync else { return }
        do {
            try await sync.setOn(on)
        } catch {
            saveFailed(error)
            return
        }
        guard on else {
            localNetworkDenied = false
            return
        }
        Task { await checkLocalNetwork() }
        await syncNow()
    }

    /// Whether a recording is, or will be, in iCloud: what the screens show and promise.
    public func inCloud(_ r: Recording) -> Bool { offersSync && syncOutline.isOn && syncs(r) }
    public func inCloud(_ context: RecordingContext) -> Bool { offersSync && syncOutline.isOn && context.sync == true }

    /// Nothing at all leaves this device, or did: with sync off here, copies may still be in iCloud.
    public var staysHere: Bool {
        guard offersSync else { return true }
        // In another account's iCloud they are as well.
        guard syncOutline.copies.isEmpty, syncOutline.stopped != .otherAccount else { return false }
        return !syncOutline.isOn || !(contexts.contains { $0.sync == true } || recordings.contains { $0.sync == true })
    }

    /// Whether deleting something deletes it on the person's other devices too.
    enum Reach {
        case onlyHere
        case everywhere
        /// Sync is off now: once it is on again.
        case everywhereLater
    }

    func reachOfDeleting(_ r: Recording) -> Reach {
        let isThere = syncOutline.copies.contains(r.id)
        // Of a context that isn't here (or a damaged recording) nobody knows whether it syncs:
        // then what is in iCloud counts, as it does for the deletion itself.
        guard offersSync, LibrarySync.syncs(r, in: contexts) ?? isThere else { return .onlyHere }
        guard syncOutline.isOn else { return isThere ? .everywhereLater : .onlyHere }
        if isThere { return .everywhere }
        // One that was never sent (iCloud is full, or it isn't finished) is only here.
        return syncOutline.sending.contains(r.id) ? .everywhere : .onlyHere
    }

    func reachOfDeleting(_ context: RecordingContext) -> Reach {
        if offersSync, context.sync == true {
            if syncOutline.isOn { return .everywhere }
            if syncOutline.copies.contains(context.id) { return .everywhereLater }
        }
        return recordings(in: context.id).lazy.map(reachOfDeleting).first { $0 != .onlyHere } ?? .onlyHere
    }

    /// Whether a copy is in iCloud, or about to be.
    private func hasCopy(_ r: Recording) -> Bool {
        syncOutline.copies.contains(r.id) || inCloud(r) && r.state == .ready
    }

    /// Recordings in a context that sync by their own setting, whatever the context does.
    func syncingByThemselves(in context: UUID) -> Int {
        offersSync ? recordings(in: context).count { $0.sync == true } : 0
    }

    /// What is to stay on this device again.
    public enum PrivateChoice: Equatable, Sendable {
        case context(UUID)
        /// With the setting it gets: private, or as its (private) context.
        case recording(UUID, Bool?)
        /// To a context that stays on this device.
        case move(UUID, to: UUID)
    }

    /// The switch on a context's page. What is in iCloud isn't taken out without a question.
    public func choose(private on: Bool, forContext id: UUID) {
        if on, let context = context(id), context.sync == true, inCloud(context) || syncOutline.copies.contains(context.id)
            || recordings(in: context.id).contains(where: { $0.sync == nil && hasCopy($0) }) {
            confirmPrivate = .context(id)
        } else {
            Task { await setSync(!on, ofContext: id) }
        }
    }

    /// A recording's "Privacy" menu.
    public func choose(_ sync: Bool?, forRecording id: UUID) {
        guard let r = recording(id), r.sync != sync else { return }
        var after = r
        after.sync = sync
        if hasCopy(r), syncs(r), !syncs(after) {
            confirmPrivate = .recording(id, sync)
        } else {
            Task { await setSync(sync, ofRecording: id) }
        }
    }

    public func makePrivate(_ choice: PrivateChoice) async {
        switch choice {
        case .context(let id): await setSync(false, ofContext: id)
        case .recording(let id, let sync): await setSync(sync, ofRecording: id)
        case .move(let id, let context):
            move(id, to: context, undo: moveUndo)
            moveUndo = nil
        }
    }

    /// Whether moving a recording to `context` takes it out of iCloud: that is asked first.
    func leavesICloud(_ r: Recording, movedTo context: UUID) -> Bool {
        var after = r
        after.contextId = context
        return hasCopy(r) && syncs(r) && !syncs(after)
    }

    /// Whether the system lets the app see devices nearby: it may have been changed in its
    /// settings. Asks nothing new: that was done when sync was turned on.
    public func checkLocalNetwork() async {
        // Nil: not known in time, so what was known stays.
        guard syncOutline.isOn, let allowed = await presence?.requestPermission() else { return }
        localNetworkDenied = !allowed && syncOutline.isOn
    }

    /// "Alleen op dit apparaat bewaren" off or on for a context. The person was asked first when
    /// that takes something out of iCloud.
    public func setSync(_ on: Bool, ofContext id: UUID) async {
        guard let context = context(id), (context.sync == true) != on else { return }
        if on { try? await sync?.allow(context: context.id) }
        changeContext(context.id, undo: nil, action: "") { $0.sync = on ? true : nil }
    }

    /// A recording's own setting; nil follows its context.
    public func setSync(_ on: Bool?, ofRecording id: UUID) async {
        guard let r = recording(id), r.sync != on, r.isDamaged != true else { return }
        var after = r
        after.sync = on
        if syncs(after) { try? await sync?.allow(recording: id) }
        edited(id) { $0.sync = on }
    }

    /// The name other devices show for this one.
    public func setDeviceName(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, var device, device.name != name else { return }
        device.name = name
        self.device = device
        let new = device, store = store
        inOrder { try await store.saveDevice(new) }
    }

    /// "Opnieuw" at a recording whose sound didn't come.
    public func fetchSounds() async {
        await sync?.fetchSounds()
    }

    // MARK: The same context on two devices

    /// Two contexts with one name: `here` was made on this device, `there` came from another.
    public struct SameContext: Equatable, Sendable {
        public let here: RecordingContext
        public let there: RecordingContext
    }

    /// To ask whether they are one (mockup 8): until they are merged or one has another name.
    public var sameContext: SameContext? {
        let received = syncOutline.receivedContexts
        for there in contexts where there.sync == true && received.contains(there.id) {
            if let here = contexts.first(where: {
                !received.contains($0.id)
                    && $0.name.compare(there.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }) {
                return SameContext(here: here, there: there)
            }
        }
        return nil
    }

    /// "Samenvoegen": the recordings and words here go to the context that was in iCloud, and sync
    /// with it. When both are there already, every device keeps the same one.
    public func mergeContexts(_ same: SameContext) {
        guard let here = context(same.here.id), let there = context(same.there.id), here.id != there.id else { return }
        let bothSync = here.sync == true
        let (keep, drop) = bothSync && here.id.uuidString < there.id.uuidString ? (here, there) : (there, here)
        var all = contexts.filter { $0.id != drop.id }
        guard let i = all.firstIndex(where: { $0.id == keep.id }) else { return }
        all[i].absorb(drop)
        all[i].edited()
        // The other name is on disk with this, before the recordings change; and they are found
        // by it when that doesn't happen.
        let moved = recordings.filter { $0.contextId == drop.id && $0.isDamaged != true }.map(\.id)
        if selection == drop.id { selection = keep.id }
        setContexts(all, deleted: [drop.id])
        for id in moved {
            if let i = recordings.firstIndex(where: { $0.id == id }) { recordings[i].contextId = keep.id }
            updateStored(id) { $0.contextId = keep.id }
        }
        mergedListChanged(for: recordings(in: keep.id).map(\.id), contextList: true)
    }

    /// "Apart houden": the one here gets this device's name with it, so they can be told apart.
    public func keepContextsApart(_ same: SameContext) {
        let name = device?.name ?? deviceName
        changeContext(same.here.id, undo: nil, action: "") { $0.name = "\($0.name) (\(name))" }
    }

    // MARK: Sound

    func lacksSound(_ r: Recording) -> Bool {
        r.state == .ready && r.isDamaged != true && !FileManager.default.fileExists(atPath: store.audioURL(for: r).path)
    }

    /// The 16 kHz sound the searches read; made from the compact one if need be, but not while
    /// something is recorded.
    func analysisAudio(for r: Recording) async throws -> RawAudioFile {
        if active != nil, !FileManager.default.fileExists(atPath: store.analysisURL(for: r.id).path) {
            throw CancellationError()
        }
        return try await store.analysisAudio(for: r, space: space)
    }

    /// Looks for suggestions in recordings from the iPhone, which doesn't do that itself, once
    /// their sound is here.
    func searchReceived() {
        guard showsSuggestions, active == nil else { return }
        for r in recordings where r.state == .ready && r.isDamaged != true && r.suggested != true
            && r.device != nil && r.device?.id != device?.id && !missingSound.contains(r.id)
            && !suggestionQueue.contains(r.id) {
            modelSearch.insert(r.id)
            queueSuggestions(r.id, first: false)
        }
    }

    func markSuggested(_ id: UUID) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].suggested != true else { return }
        recordings[i].suggested = true
        updateStored(id) { $0.suggested = true }
    }

    // MARK: Editing

    /// Someone starts to change this recording's words or speakers, with places and numbers of the
    /// text as it is now: what comes in waits until ``endEditing(_:)``.
    public func beginEditing(_ id: UUID) { beingEdited[id, default: 0] += 1 }

    public func endEditing(_ id: UUID) {
        guard let count = beingEdited[id] else { return }
        beingEdited[id] = count > 1 ? count - 1 : nil
        if count == 1 { syncSoon() }
    }

    // MARK: SyncedLibrary

    public var canSync: Bool { contextsWritable }
    public var isRecording: Bool { active != nil }

    public func changeContexts(_ change: @Sendable (inout [RecordingContext]) -> Void) async throws {
        let old = contexts
        var all = contexts
        change(&all)
        // Saved also when it is shown so already: an earlier save may have failed, and sync goes
        // on from here as if this is on disk.
        guard all != old else { return try await saveContexts(all).value }
        contexts = all
        if let id = selection, old.contains(where: { $0.id == id }) { selection = context(id)?.id }
        try await saveContexts(all).value
        for context in all where old.first(where: { $0.id == context.id })?.terms != context.terms {
            mergedListChanged(for: recordings(in: context.id).map(\.id), contextList: true)
        }
    }

    public func changeRecording<Result: Sendable>(
        _ id: UUID, _ change: @Sendable (inout Recording, inout Transcript) -> Result
    ) async throws -> Result? {
        _ = await transcript(for: id)
        // In one go from here on: no edit can come in between.
        guard beingEdited[id] == nil, let i = recordings.firstIndex(where: { $0.id == id }),
              recordings[i].state == .ready, recordings[i].isDamaged != true, var transcript = transcripts[id]
        else { return nil }
        let old = recordings[i], oldTranscript = transcript
        var new = old
        let result = change(&new, &transcript)
        recordings[i] = new
        if transcript != oldTranscript { show(transcript, for: id) }
        // The text always goes with it, for the same reason as in ``changeContexts(_:)``.
        let store = store
        try await inOrder { [new, transcript] in try await store.saveSynced(new, transcript: transcript) }.value
        if new.words != old.words || new.contextId != old.contextId { mergedListChanged(for: [id]) }
        return result
    }

    public func added(_ recording: Recording) {
        guard self.recording(recording.id) == nil else { return }
        missingSound.insert(recording.id)
        recordings.append(recording)
        recordings.sort { $0.createdAt > $1.createdAt }
    }

    public func removeDeletedElsewhere(_ id: UUID) async throws -> Bool {
        guard beingEdited[id] == nil else { return false }
        await remove(id, elsewhere: true)
        return true
    }

    public func soundArrived(for id: UUID) {
        missingSound.remove(id)
        searchReceived()
    }

    public func show(_ status: SyncStatus) { syncStatus = status }

    // MARK: Who records

    /// Says to the person's other devices nearby that this one records, and looks whether one of
    /// them does too. `refusing`: a recording that just began stops when that is found in the first
    /// two seconds. After that, or when it went on after a pause, both go on, and the screen says
    /// so.
    func lookAround(refusing: Bool) {
        lookingAround?.cancel()
        guard let presence, let device, let key = syncStatus.key, syncStatus.isOn, let id = active?.id else { return }
        let began = clock(), first = firstLook, whole = wholeLook
        presence.announce(NearbyRecorder(device: device, startedAt: began, isSettled: !refusing), key: key)
        let found = Found()
        found.isSettled = !refusing
        let settling = refusing ? Task { [weak self] in
            try? await Task.sleep(for: first)
            guard !Task.isCancelled else { return }
            found.isSettled = true
            presence.announce(NearbyRecorder(device: device, startedAt: began, isSettled: true), key: key)
            self?.recordsToo(found.others)
        } : nil
        lookingAround = Task { [weak self] in
            await withTaskCancellationHandler {
                // Once more for as long as someone else records: the screen says so until they stop.
                repeat {
                    found.others = []
                    for await others in presence.look(for: whole, me: device.id, key: key) {
                        guard !Task.isCancelled, let self else { return }
                        found.others = others
                        if found.isSettled {
                            self.recordsToo(others)
                        } else if let other = others.first(where: { $0.goesOn(asSeenFrom: began, by: device.id) }) {
                            settling?.cancel()
                            // On its own: this look ends with the recording.
                            Task { await self.refuse(id, because: other.device.name) }
                            return
                        }
                    }
                    // Also when there was nothing to look with: this device goes on.
                    await settling?.value
                    // Nobody was found: nor does the one of before a pause still record.
                    if !Task.isCancelled { self?.recordsToo(found.others) }
                } while !Task.isCancelled && self?.active?.alsoRecording != nil
            } onCancel: {
                settling?.cancel()
            }
        }
    }

    /// What was found nearby, for both parts of a look.
    @MainActor private final class Found {
        var others: [NearbyRecorder] = []
        var isSettled = false
    }

    private func recordsToo(_ others: [NearbyRecorder]) {
        guard active?.isStopping == false else { return }
        active?.alsoRecording = others.first(where: \.isSettled)?.device.name
    }

    func stopLookingAround() {
        lookingAround?.cancel()
        lookingAround = nil
        presence?.stopAnnouncing()
    }

    // MARK: When it recorded

    /// The recording being made records from now on.
    func beginStretch(now: Date = .now) {
        guard let id = active?.id, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        saveStretches((recordings[i].recorded ?? []) + [RecordedStretch(start: now)], of: id)
    }

    func endStretch(now: Date = .now) {
        guard let id = active?.id, var all = recording(id)?.recorded, let last = all.last, last.end == nil else { return }
        all[all.count - 1] = RecordedStretch(start: last.start, end: now)
        saveStretches(all, of: id)
    }

    /// After a crash the last stretch has no end: the length of the sound says when that was.
    func endOpenStretch(of id: UUID) async {
        guard let last = recording(id)?.recorded?.last, last.end == nil else { return }
        let length = await recordedLength(of: id) ?? 0
        guard var all = recording(id)?.recorded, all.last == last else { return }
        let rest = max(0, length - RecordedStretch.length(all.dropLast()))
        all[all.count - 1] = RecordedStretch(start: last.start, end: last.start.addingTimeInterval(rest))
        saveStretches(all, of: id)
    }

    private func saveStretches(_ stretches: [RecordedStretch], of id: UUID) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].recorded = stretches
        updateStored(id) { $0.recorded = stretches }
    }

    /// Recordings another device made of the same moment: more than half of the shorter one
    /// (mockup 7).
    public func recordedAtTheSameTime(as r: Recording) -> [Recording] {
        guard let device = r.device, let mine = r.recorded else { return [] }
        let length = RecordedStretch.length(mine)
        return recordings.filter { other in
            guard other.id != r.id, let theirs = other.recorded, let their = other.device, their.id != device.id else { return false }
            let shorter = min(length, RecordedStretch.length(theirs))
            return shorter > 0 && RecordedStretch.overlap(mine, theirs) > shorter / 2
        }
    }
}

extension Transcript {
    /// This text with its speakers numbered as in `now`, a later version of it, and which number
    /// each got. Sync may have given a number to someone else (ADR 0012 section 6), so a speaker
    /// is who says most of their words now.
    func numbered(as now: Transcript) -> (Transcript, [UInt32: UInt32]) {
        struct Place: Hashable { var start, end: Double }
        var speakers: [Place: UInt32] = [:]
        for sentence in now.segments.flatMap(\.sentences) {
            for word in sentence.words { speakers[Place(start: word.start, end: word.end)] = sentence.speaker }
        }
        var words: [UInt32: [UInt32: Int]] = [:]
        for sentence in segments.flatMap(\.sentences) {
            guard let speaker = sentence.speaker else { continue }
            for word in sentence.words {
                if let other = speakers[Place(start: word.start, end: word.end)] { words[speaker, default: [:]][other, default: 0] += 1 }
            }
        }
        let known = Set(self.speakers.map(\.id)).union(segments.flatMap(\.sentences).compactMap(\.speaker))
        let taken = Set(now.speakers.map(\.id)).union(speakers.values)
        var free = (known.union(taken).max() ?? 0) + 1
        var numbers: [UInt32: UInt32] = [:]
        for id in known.sorted() {
            // On a tie the lowest, so it is the same each time.
            if let most = words[id]?.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) {
                numbers[id] = most.key
            } else if taken.contains(id), now.speakers.first(where: { $0.id == id }) != self.speakers.first(where: { $0.id == id }) {
                // Nobody says their words any more, and the number is someone else's.
                numbers[id] = free
                free += 1
            } else {
                numbers[id] = id
            }
        }
        var new = self
        for i in new.segments.indices {
            for j in new.segments[i].sentences.indices {
                new.segments[i].sentences[j].speaker = new.segments[i].sentences[j].speaker.map { numbers[$0] ?? $0 }
            }
        }
        var seen: Set<UInt32> = []
        new.speakers = self.speakers.compactMap { speaker in
            var speaker = speaker
            speaker.id = numbers[speaker.id] ?? speaker.id
            return seen.insert(speaker.id).inserted ? speaker : nil
        }
        return (new, numbers)
    }
}
