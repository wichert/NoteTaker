import AVFoundation
import Foundation
import Observation
import SttKit

/// Where the speech models come from. `.real` downloads and loads Parakeet and Silero; `.fake` uses
/// placeholder engines (tests, previews).
public struct ModelProvider: Sendable {
    public var isDownloaded: @Sendable () -> Bool
    public var load: @Sendable (@escaping @Sendable (SpeechModels.Progress) -> Void) async throws -> Engines
    /// For suggestions after a recording (ADR 0007). The fake one is not available, so only
    /// names are checked.
    public var languageModel: any LanguageModel = FakeLanguageModel(available: false)

    public static func real(_ models: SpeechModels) -> ModelProvider {
        ModelProvider(
            isDownloaded: { models.isDownloaded }, load: { try await models.load(progress: $0) },
            languageModel: FoundationLanguageModel())
    }

    public static let fake = ModelProvider(isDownloaded: { true }, load: { _ in .fake })

    public func with(languageModel: any LanguageModel) -> ModelProvider {
        var p = self
        p.languageModel = languageModel
        return p
    }
}

/// Where recordings get their audio. `.microphone` is the Mac's input (and for a meeting, also
/// the sound the Mac plays); tests play samples instead.
public struct AudioInput: Sendable {
    public var permission: @Sendable () -> MicrophoneCapture.Permission
    public var requestPermission: @Sendable () async -> Bool
    public var makeCapture: @Sendable () -> any AudioCapture
    /// For an online meeting on this Mac (``Recording/Source/meeting``).
    public var makeMeetingCapture: @Sendable () -> any AudioCapture

    /// Without `makeMeetingCapture`, a meeting is `makeCapture`'s audio with a silent Mac.
    public init(
        permission: @escaping @Sendable () -> MicrophoneCapture.Permission,
        requestPermission: @escaping @Sendable () async -> Bool,
        makeCapture: @escaping @Sendable () -> any AudioCapture,
        makeMeetingCapture: (@Sendable () -> any AudioCapture)? = nil
    ) {
        self.permission = permission
        self.requestPermission = requestPermission
        self.makeCapture = makeCapture
        self.makeMeetingCapture = makeMeetingCapture
            ?? { MeetingCapture(microphone: makeCapture(), system: FakeAudioCapture(samples: [])) }
    }

    public static let microphone = AudioInput(
        permission: { MicrophoneCapture.permission },
        requestPermission: { await MicrophoneCapture.requestPermission() },
        makeCapture: { MicrophoneCapture() },
        makeMeetingCapture: { MeetingCapture() })

    /// Plays `samples` as the "microphone", then silence until stopped.
    public static func fake(_ samples: [Float], speed: Double = .infinity, permitted: Bool = true) -> AudioInput {
        AudioInput(
            permission: { permitted ? .granted : .denied },
            requestPermission: { permitted },
            makeCapture: { FakeAudioCapture(samples: samples, speed: speed) })
    }
}

/// The recording being made: what the recording screen shows.
public struct ActiveRecording: Equatable, Sendable {
    public let id: UUID
    public var status = LiveRecording.Status()
    /// Final and live text by segment id.
    public var segments: [UInt64: Segment] = [:]
    public var isPaused = false
    /// An online meeting: the microphone and the Mac's sound.
    public var isMeeting = false
    /// For a meeting: whether any sound from the Mac has come in yet.
    public var macSoundHeard: Bool?
    /// A meeting that has gone on for a while without any sound from the Mac: most likely the
    /// permission to record it is missing.
    public var hearsNothingFromTheMac: Bool { isMeeting && macSoundHeard == false && status.duration >= 30 }
    /// Stop was pressed: the last words are being transcribed.
    public var isStopping = false
    /// After Stop: how far telling the speakers apart is, 0...1.
    public var speakerProgress: Double?

    /// In time order.
    public var orderedSegments: [Segment] { segments.values.sorted { $0.start < $1.start } }
}

/// The library: recordings, their imports, and the one-time model setup.
@MainActor @Observable
public final class AppModel {
    public enum Setup: Equatable {
        /// The models are not on this Mac yet: show the setup screen.
        case needed
        case downloading(SpeechModels.Progress, startedAt: Date)
        case failed(String)
        /// Downloaded. The engines may still be loading; imports wait for them.
        case ready
    }

    public private(set) var setup: Setup = .needed
    public private(set) var recordings: [Recording] = []
    /// Progress of the recording being imported, 0...1.
    public private(set) var importProgress: [UUID: Double] = [:]
    /// Segments finished so far, for the recording being imported.
    public private(set) var liveSegments: [UUID: [Segment]] = [:]
    /// Recordings waiting for their turn (the first one is being imported).
    /// Recordings waiting for suggestions (after any transcription), in order.
    public private(set) var suggestionQueue: [UUID] = []
    /// The recording whose suggestions are being looked for.
    public private(set) var suggesting: UUID?
    public private(set) var queue: [UUID] = []
    /// The recording shown in the window. New imports are selected.
    public var selection: UUID?
    /// The recording being made, if any.
    public private(set) var active: ActiveRecording?
    /// Recording was refused: the microphone is not allowed (the view explains where to allow it).
    public var microphoneDenied = false
    /// Something went wrong with a recording, for an alert.
    public var recordingError: String?
    /// Recording was asked for with little room left on the Mac: ask first
    /// (``startRecording(now:anyway:)`` with `anyway`).
    public var lowSpaceWarning = false
    /// What ``lowSpaceWarning`` was about: a meeting or a plain recording.
    public private(set) var lowSpaceForMeeting = false
    /// Another copy of the app has this library open: this one shows only a message.
    public private(set) var libraryInUse = false
    /// A change could not be saved (the disk is full, for one), for an alert.
    public var saveError: String?
    /// Recordings whose transcript file could not be read (it is left as it is).
    public private(set) var unreadableTranscripts: Set<UUID> = []

    public let store: RecordingStore
    private let models: ModelProvider
    private let input: AudioInput
    private let space: DiskSpace
    /// Whether the library is locked against other copies of the app (``libraryInUse``).
    private let exclusive: Bool
    private var libraryLock: LibraryLock?
    private var session: LiveRecording?
    private var capture: (any AudioCapture)?
    private var captureTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var engines: Engines?
    private var engineLoad: Task<Engines, Error>?
    private var worker: Task<Void, Never>?
    private var current: (id: UUID, task: Task<Void, Never>)?
    /// Transcripts read so far (see ``transcript(for:)``), updated by edits.
    public private(set) var transcripts: [UUID: Transcript] = [:]
    private var saving: Task<Void, Never>?
    /// The user's word lists, in sidebar order (see WordLists.swift).
    public internal(set) var wordLists: [WordList] = []
    var savingWordLists: Task<Void, Never>?

    /// `exclusive`: lock the library, so a second copy of the app shows ``libraryInUse`` (the app
    /// does; tests that open a library twice do not).
    public init(
        store: RecordingStore, models: ModelProvider, input: AudioInput = .microphone, space: DiskSpace = .system,
        exclusive: Bool = false
    ) {
        self.store = store
        self.models = models
        self.input = input
        self.space = space
        self.exclusive = exclusive
    }

    /// The app's own folders and the real models. Debug builds launched with
    /// `-FakeMicrophoneFile /path/to/audio` record that file instead of the microphone, and with
    /// `-LibraryFolder /path` keep recordings and word lists there (the models stay where they are).
    public static func live() -> AppModel {
        #if DEBUG
        let defaults = UserDefaults.standard
        let store = defaults.string(forKey: "LibraryFolder").map { RecordingStore(baseDirectory: URL(fileURLWithPath: $0)) }
            ?? RecordingStore()
        if let path = defaults.string(forKey: "FakeMicrophoneFile") {
            return AppModel(
                store: store, models: .real(SpeechModels()), input: .playing(URL(fileURLWithPath: path)), exclusive: true)
        }
        return AppModel(store: store, models: .real(SpeechModels()), exclusive: true)
        #else
        return AppModel(store: RecordingStore(), models: .real(SpeechModels()), exclusive: true)
        #endif
    }

    // MARK: Setup

    public func start() async {
        if exclusive {
            guard libraryLock == nil else { return }
            guard let lock = LibraryLock.acquire(store) else {
                libraryInUse = true
                return
            }
            libraryLock = lock
        }
        recordings = await store.all()
        wordLists = await store.wordLists()
        if models.isDownloaded() {
            setup = .ready
            loadEngines(progress: { _ in })
        } else {
            setup = .needed
        }
        for r in recordings where r.state == .importing { enqueue(r.id) }
        // An interrupted recording: show it, with the choice to continue or finish it.
        if let r = recordings.first(where: { $0.state == .recording }) { selection = r.id }
    }

    public func downloadModels() {
        if case .downloading = setup { return }
        let started = Date.now
        setup = .downloading(.init(fraction: 0, stage: .downloading), startedAt: started)
        loadEngines { [weak self] p in
            Task { @MainActor in
                guard let self, case .downloading = self.setup else { return }
                self.setup = .downloading(p, startedAt: started)
            }
        }
        Task {
            do {
                _ = try await engineLoad?.value
                setup = .ready
            } catch {
                setup = .failed(Self.describe(error))
            }
        }
    }

    private func loadEngines(progress: @escaping @Sendable (SpeechModels.Progress) -> Void) {
        guard engineLoad == nil else { return }
        let models = models
        let task = Task { try await models.load(progress) }
        engineLoad = task
        Task {
            do {
                engines = try await task.value
            } catch {
                engineLoad = nil // a later attempt can retry
            }
        }
    }

    func readyEngines() async throws -> Engines {
        if let engines { return engines }
        if engineLoad == nil { loadEngines(progress: { _ in }) }
        guard let engineLoad else { throw CancellationError() }
        return try await engineLoad.value
    }

    // MARK: Library

    /// Adds the files to the library and transcribes them one after another.
    /// Returns the new recordings' ids.
    @discardableResult
    public func importFiles(_ urls: [URL]) async -> [UUID] {
        var added: [UUID] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if await !roomToImport(url) {
                recordingError = String(localized: "Er is niet genoeg ruimte op deze Mac om „\(url.lastPathComponent)” toe te voegen.", bundle: .module)
                continue
            }
            guard let recording = try? await store.add(copying: url, wordList: wordListInUse) else {
                recordingError = String(localized: "„\(url.lastPathComponent)” kan niet worden toegevoegd.", bundle: .module)
                continue
            }
            recordings.insert(recording, at: 0)
            added.append(recording.id)
            enqueue(recording.id)
        }
        recordings.sort { $0.createdAt > $1.createdAt }
        if let first = added.first { selection = first }
        return added
    }

    /// Whether the copy, its 16 kHz version (4 bytes per sample) and some room to spare fit.
    private func roomToImport(_ url: URL) async -> Bool {
        guard let free = space.available(store.root) else { return true }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let seconds = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
        let decoded = seconds.isFinite ? Int64(seconds * 16_000 * 4) : 0
        return free >= size + decoded + DiskSpace.stopBelow
    }

    public func recording(_ id: UUID) -> Recording? { recordings.first { $0.id == id } }

    /// Gives a recording another title, also while it is being recorded or imported. Shown at
    /// once, saved in the order made, and undone in one step.
    public func rename(_ id: UUID, to title: String, undo: UndoManager? = nil) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let i = recordings.firstIndex(where: { $0.id == id }),
              recordings[i].isDamaged != true, recordings[i].title != title else { return }
        let old = recordings[i].title
        recordings[i].title = title
        let store = store, previous = saving
        saving = Task { [weak self] in
            await previous?.value
            do {
                try await store.rename(id, to: title)
            } catch {
                self?.saveFailed(error)
            }
        }
        let action = String(localized: "Naam wijzigen", bundle: .module)
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.rename(id, to: old, undo: undo) }
        }
        undo?.setActionName(action)
    }

    /// Moves the recording to the Trash (stopping its import first).
    public func delete(_ id: UUID) async {
        queue.removeAll { $0 == id }
        suggestionQueue.removeAll { $0 == id }
        if selection == id { selection = nil }
        if current?.id == id { current?.task.cancel() }
        recordings.removeAll { $0.id == id }
        transcripts[id] = nil
        liveSegments[id] = nil
        importProgress[id] = nil
        try? await store.delete(id)
    }

    public func retry(_ id: UUID) async {
        guard var r = recording(id), r.state == .failed else { return }
        r.state = .importing
        r.failure = nil
        replace(r)
        try? await store.save(r)
        enqueue(id)
    }

    /// The stored transcript of a finished recording.
    public func transcript(for id: UUID) async -> Transcript? {
        if let t = transcripts[id] { return t }
        let loaded: Transcript?
        do {
            loaded = try await store.transcript(for: id)
        } catch {
            unreadableTranscripts.insert(id)
            return nil
        }
        guard let t = loaded else { return nil }
        // Another caller may have loaded and changed it meanwhile: that one stays.
        if let t = transcripts[id] { return t }
        transcripts[id] = t
        return t
    }

    public func audioURL(for recording: Recording) -> URL { store.audioURL(for: recording) }

    // MARK: Speakers

    /// "Spreker 3", or the name the user gave.
    nonisolated public static func speakerName(_ id: UInt32, in transcript: Transcript) -> String {
        transcriptSpeakerLabel(transcript: transcript, id: id, fallback: speakerFallback)
    }

    /// How unnamed speakers are called; `{}` becomes the number.
    nonisolated static var speakerFallback: String {
        String(localized: "Spreker {}", bundle: .module, comment: "An unnamed speaker; {} is their number")
    }

    /// Names a speaker everywhere in the recording. If someone else already has that name, nothing
    /// changes yet and their number is returned: ask whether they are the same person
    /// (``mergeSpeakers(_:from:into:name:undo:)``), or rename anyway with `force`.
    @discardableResult
    public func renameSpeaker(
        _ id: UUID, speaker: UInt32, to name: String, force: Bool = false, undo: UndoManager? = nil
    ) async -> UInt32? {
        guard let t = await transcript(for: id) else { return nil }
        if !force, let other = transcriptSpeakerNamed(transcript: t, name: name, except: speaker) { return other }
        await edit(id, undo: undo, action: String(localized: "Naam geven", bundle: .module)) {
            transcriptRenameSpeaker(transcript: $0, id: speaker, name: name)
        }
        return nil
    }

    /// Everything `from` says becomes `into`'s (two names for one person).
    public func mergeSpeakers(_ id: UUID, from: UInt32, into: UInt32, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Sprekers samenvoegen", bundle: .module)) {
            transcriptMergeSpeakers(transcript: $0, from: from, into: into)
        }
    }

    /// Gives a paragraph to another speaker, or to a new one (`nil`).
    public func setSpeaker(_ id: UUID, of paragraph: Paragraph, to speaker: UInt32?, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Andere spreker", bundle: .module)) { t in
            transcriptSetSpeaker(
                transcript: t, start: paragraph.start, end: paragraph.end,
                speaker: speaker ?? transcriptNewSpeakerId(transcript: t))
        }
    }

    /// Gives selected words (by place among all words) to another speaker, or to a new one
    /// (`nil`): where they start or end inside a sentence, it is split.
    public func giveWords(_ id: UUID, first: UInt32, count: UInt32, to speaker: UInt32?, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Andere spreker", bundle: .module)) {
            transcriptGiveWords(transcript: $0, first: first, count: count, speaker: speaker)
        }
    }

    /// Changes a stored transcript, saves it, and makes the change undoable.
    private func edit(_ id: UUID, undo: UndoManager?, action: String, _ change: (Transcript) -> Transcript) async {
        guard let old = await transcript(for: id) else { return }
        let new = change(old)
        guard new != old else { return }
        replaceTranscript(id, with: new, undo: undo, action: action)
    }

    /// Shows `new` at once and registers the way back (synchronously, so undo and redo pair up);
    /// saves happen in the order made.
    func replaceTranscript(_ id: UUID, with new: Transcript, undo: UndoManager?, action: String) {
        guard let old = transcripts[id] else { return }
        transcripts[id] = new
        let store = store, previous = saving
        saving = Task { [weak self] in
            await previous?.value
            do {
                try await store.saveTranscript(new, for: id)
            } catch {
                self?.saveFailed(error)
            }
        }
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.replaceTranscript(id, with: old, undo: undo, action: action) }
        }
        undo?.setActionName(action)
    }

    func saveFailed(_ error: Error) {
        saveError = String(
            localized: "Een wijziging kon niet worden bewaard. Misschien is er te weinig ruimte op deze Mac.", bundle: .module)
    }

    /// Waits until every edit is on disk.
    public func saved() async {
        await saving?.value
        await savingWordLists?.value
    }

    // MARK: Recording

    public var canRecord: Bool { setup == .ready && active == nil }

    /// A recording interrupted by a quit or crash: neither being recorded nor being finished.
    public func isInterrupted(_ recording: Recording) -> Bool {
        recording.state == .recording && active?.id != recording.id && !queue.contains(recording.id)
    }

    /// Starts a new recording from the microphone, or with `meeting` an online meeting on this Mac
    /// (the microphone and the Mac's sound). With little room left on the Mac it asks first
    /// (``lowSpaceWarning``); `anyway` is the answer.
    public func startRecording(meeting: Bool = false, now: Date = .now, anyway: Bool = false) async {
        lowSpaceForMeeting = meeting
        guard canRecord, roomToRecord(anyway: anyway), await microphoneAllowed() else { return }
        do {
            let when = now.formatted(.dateTime.day().month().hour().minute())
            let title = meeting
                ? String(localized: "Vergadering \(when)", bundle: .module)
                : String(localized: "Opname \(when)", bundle: .module)
            let recording = try await store.addRecording(
                title: title, wordList: wordListInUse, source: meeting ? .meeting : .microphone, now: now)
            recordings.insert(recording, at: 0)
            selection = recording.id
            try await record(recording)
        } catch {
            fail(error)
        }
    }

    private func roomToRecord(anyway: Bool) -> Bool {
        switch space.level(at: store.root) {
        case .enough: return true
        case .low:
            if anyway { return true }
            lowSpaceWarning = true
            return false
        case .full:
            recordingError = String(localized: "Er is niet genoeg ruimte op deze Mac om op te nemen. Maak eerst ruimte vrij.", bundle: .module)
            return false
        }
    }

    /// Records on into an interrupted recording, after what was already captured.
    public func continueRecording(_ id: UUID) async {
        guard canRecord, let recording = recording(id), isInterrupted(recording), roomToRecord(anyway: true),
              await microphoneAllowed() else { return }
        selection = id
        do {
            try await record(recording)
        } catch {
            fail(error)
        }
    }

    /// Transcribes the rest of an interrupted recording and makes it ready, without recording more.
    public func finishInterrupted(_ id: UUID) {
        guard let recording = recording(id), isInterrupted(recording) else { return }
        enqueue(id)
    }

    public func pauseRecording() {
        guard active?.isStopping == false else { return }
        capture?.pause()
        active?.isPaused = true
    }

    public func resumeRecording() {
        guard active?.isStopping == false else { return }
        do {
            try capture?.resume()
            active?.isPaused = false
        } catch {
            recordingError = String(localized: "De microfoon kan niet verder opnemen.", bundle: .module)
        }
    }

    /// Stops recording and waits for the last words to be transcribed.
    public func stopRecording() async {
        guard let id = active?.id, active?.isStopping == false, let session else { return }
        active?.isStopping = true
        capture?.stop()
        await captureTask?.value
        do {
            let done = try await session.finish()
            replace(done)
            transcripts[id] = nil
            findSuggestions(id)
        } catch {
            // The audio and journal are on disk: it shows as interrupted and can be finished later.
            recordingError = String(localized: "De opname is bewaard, maar nog niet helemaal uitgeschreven.", bundle: .module)
        }
        await eventTask?.value
        clearRecording()
    }

    private func microphoneAllowed() async -> Bool {
        switch input.permission() {
        case .granted: return true
        case .denied:
            microphoneDenied = true
            return false
        case .undetermined:
            let allowed = await input.requestPermission()
            if !allowed { microphoneDenied = true }
            return allowed
        }
    }

    private func record(_ recording: Recording) async throws {
        let id = recording.id
        let meeting = recording.source == .meeting
        active = ActiveRecording(id: id, isMeeting: meeting)
        let engines = try await readyEngines()
        let session = try await LiveRecording.open(
            recording, store: store, engines: engines, mode: .record, space: space)
        self.session = session
        for segment in await session.transcript().segments { active?.segments[segment.id] = segment }
        let capture = meeting ? input.makeMeetingCapture() : input.makeCapture()
        let stream = try capture.start()
        self.capture = capture
        eventTask = Task {
            for await event in session.events { apply(event) }
        }
        captureTask = Task {
            do {
                try await session.record(from: stream)
            } catch RecordingError.diskFull {
                recordingError = String(localized: "Deze Mac is bijna vol. De opname is gestopt en bewaard.", bundle: .module)
                Task { await stopRecording() }
            } catch {
                recordingError = String(localized: "De microfoon is gestopt. Wat al is opgenomen, is bewaard.", bundle: .module)
                Task { await stopRecording() }
            }
        }
    }

    private func apply(_ event: LiveRecording.Event) {
        switch event {
        case .status(let status):
            active?.status = status
            if active?.isMeeting == true { active?.macSoundHeard = capture?.macSoundHeard }
        case .speakers(let p): active?.speakerProgress = p
        case .transcript(.speakersUpdated): break
        case .transcript(.updated(let segment)), .transcript(.finalized(let segment)):
            active?.segments[segment.id] = segment
        case .transcript(.removed(let id)): active?.segments[id] = nil
        case .failed:
            recordingError = String(localized: "Het uitschrijven is gestopt. De opname zelf gaat door.", bundle: .module)
        }
    }

    private func fail(_ error: Error) {
        capture?.stop()
        clearRecording()
        recordingError = String(localized: "Opnemen is niet gelukt.", bundle: .module)
    }

    private func clearRecording() {
        active = nil
        session = nil
        capture = nil
        captureTask = nil
        eventTask = nil
    }

    // MARK: Import queue

    private func enqueue(_ id: UUID) {
        guard !queue.contains(id) else { return }
        queue.append(id)
        if worker == nil {
            worker = Task { await drain() }
        }
    }

    /// Transcribes what is queued, then looks for suggestions, one recording at a time.
    private func drain() async {
        while true {
            if let id = queue.first {
                if let recording = recording(id) {
                    let task = Task {
                        if recording.state == .recording { await runFinish(recording) } else { await runImport(recording) }
                    }
                    current = (id, task)
                    await task.value
                    current = nil
                }
                queue.removeAll { $0 == id }
            } else if let id = suggestionQueue.first {
                let task = Task { await runSuggestions(id) }
                current = (id, task)
                suggesting = id
                await task.value
                suggesting = nil
                current = nil
                suggestionQueue.removeAll { $0 == id }
            } else {
                break
            }
        }
        worker = nil
    }

    // MARK: Suggestions

    /// Looks for suggestions in a finished recording, in the background (after any
    /// transcription). Done after every recording and import.
    public func findSuggestions(_ id: UUID) {
        guard !suggestionQueue.contains(id) else { return }
        suggestionQueue.append(id)
        if worker == nil {
            worker = Task { await drain() }
        }
    }

    /// Whether suggestions are made with the language model, or only for names.
    public var canSuggestWords: Bool { models.languageModel.isAvailable }

    private func runSuggestions(_ id: UUID) async {
        // If the transcript changes meanwhile (a fix), look again.
        for _ in 0..<3 {
            guard let recording = recording(id), recording.state == .ready, let old = await transcript(for: id) else {
                return
            }
            do {
                let engines = try await readyEngines()
                let audio = try MappedAudioFile(url: store.analysisURL(for: id))
                let result = try await Suggestions.find(
                    old, terms: (recording.wordList ?? []).map(\.term), audio: audio, asr: engines.asr,
                    model: models.languageModel)
                guard transcripts[id] == old else { continue }
                if result.transcript != old { replaceTranscript(id, with: result.transcript, undo: nil, action: "") }
                return
            } catch {
                return
            }
        }
    }

    /// Takes a suggestion over: its words are written and locked. One undo step.
    public func acceptSuggestion(_ id: UUID, suggestion: UInt32, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Suggestie overnemen", bundle: .module)) {
            Suggestions.accept($0, id: suggestion)
        }
    }

    /// Ignores a suggestion: it is not made again. One undo step.
    public func dismissSuggestion(_ id: UUID, suggestion: UInt32, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Suggestie negeren", bundle: .module)) {
            Suggestions.dismiss($0, id: suggestion)
        }
    }

    private func runImport(_ recording: Recording) async {
        let id = recording.id
        do {
            let engines = try await readyEngines()
            importProgress[id] = 0
            liveSegments[id] = []
            for try await event in RecordingImport.run(recording, store: store, engines: engines) {
                switch event {
                case .progress(let p): importProgress[id] = p
                case .transcript(.finalized(let segment)): liveSegments[id, default: []].append(segment)
                case .transcript: break
                case .finished(let r):
                    replace(r)
                    if r.state == .ready { findSuggestions(id) }
                }
            }
        } catch is CancellationError {
            // Deleted, or the app is quitting: it stays "importing" and resumes next launch.
        } catch {
            if let stored = await store.all().first(where: { $0.id == id }) { replace(stored) }
        }
        importProgress[id] = nil
        liveSegments[id] = nil
    }

    /// Finishes an interrupted recording, with progress like an import.
    private func runFinish(_ recording: Recording) async {
        let id = recording.id
        do {
            let engines = try await readyEngines()
            let session = try await LiveRecording.open(recording, store: store, engines: engines, mode: .finish)
            importProgress[id] = 0
            liveSegments[id] = await session.transcript().segments
            let events = Task {
                for await event in session.events {
                    switch event {
                    case .status(let s) where s.duration > 0: importProgress[id] = 1 - s.backlog / s.duration
                    case .transcript(.finalized(let segment)): liveSegments[id, default: []].append(segment)
                    default: break
                    }
                }
            }
            replace(try await session.finish())
            await events.value
            findSuggestions(id)
        } catch {
            recordingError = String(localized: "Het afronden is niet gelukt. Probeer het later opnieuw.", bundle: .module)
        }
        importProgress[id] = nil
        liveSegments[id] = nil
    }

    /// Puts in what an import, a recording or the store returned. The title stays: a rename may
    /// still be on its way to disk.
    private func replace(_ r: Recording) {
        guard let i = recordings.firstIndex(where: { $0.id == r.id }) else { return }
        var r = r
        r.title = recordings[i].title
        recordings[i] = r
    }

    static func describe(_ error: Error) -> String {
        if let url = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(url.code) {
            return String(localized: "Geen internetverbinding. Probeer het opnieuw zodra je online bent.", bundle: .module)
        }
        return String(localized: "Het downloaden is niet gelukt. Probeer het opnieuw.", bundle: .module)
    }
}

#if DEBUG
extension AudioInput {
    /// Plays `file` at real time as the "microphone" (Debug builds: checking the recording screens
    /// without speaking). Launch with `-FakeMicrophoneFile /path/to/audio`.
    public static func playing(_ file: URL) -> AudioInput {
        AudioInput(permission: { .granted }, requestPermission: { true }, makeCapture: { FilePlaybackCapture(file: file) })
    }
}

/// Decodes a file, then delivers it like ``FakeAudioCapture`` at real time.
final class FilePlaybackCapture: AudioCapture, @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var inner: FakeAudioCapture?
    private var task: Task<Void, Never>?

    init(file: URL) { self.file = file }

    func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let file = file
        let task = Task { [weak self] in
            do {
                let raw = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".f32")
                defer { try? FileManager.default.removeItem(at: raw) }
                try await AudioDecoder.decode(file, to: raw)
                let inner = FakeAudioCapture(samples: try MappedAudioFile(url: raw).read(0..<Int.max), speed: 1)
                self?.lock.withLock { self?.inner = inner }
                for try await chunk in try inner.start() { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        lock.withLock { self.task = task }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func pause() { lock.withLock { inner }?.pause() }
    func resume() throws { try lock.withLock { inner }?.resume() }
    func stop() {
        let (inner, task) = lock.withLock { (self.inner, self.task) }
        inner?.stop()
        task?.cancel()
    }
}
#endif
