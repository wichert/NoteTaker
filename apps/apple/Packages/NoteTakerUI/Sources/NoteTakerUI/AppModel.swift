import AVFoundation
import Foundation
import Observation
import os
import RecordingActivity
import SttKit

/// Where the speech models come from. `.real` downloads and loads Parakeet and Silero; `.fake` uses
/// placeholder engines (tests, previews).
public struct ModelProvider: Sendable {
    public var isDownloaded: @Sendable () -> Bool
    public var load: @Sendable (@escaping @Sendable (SpeechModels.Progress) -> Void) async throws -> Engines
    /// For suggestions after a recording (ADR 0007). The fake one is not available, so only
    /// names are checked.
    public var languageModel: any LanguageModel = FakeLanguageModel(available: false)
    /// Bytes the downloaded models take, for the settings (iOS); nil when unknown. Reads the
    /// models' folder, so not on the main actor.
    public var diskUsage: @Sendable () async -> Int64? = { nil }

    public static func real(_ models: SpeechModels) -> ModelProvider {
        ModelProvider(
            isDownloaded: { models.isDownloaded }, load: { try await models.load(progress: $0) },
            languageModel: FoundationLanguageModel(),
            diskUsage: {
                let bytes = await Task.detached(priority: .utility) { models.diskUsage() }.value
                return bytes > 0 ? bytes : nil
            })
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
    /// Whether online meetings can be recorded here: on a Mac, not on iOS, where no app may
    /// record what others play (ADR 0011). Without it the meeting buttons are hidden.
    public var canRecordMeetings: Bool
    /// The system taking the microphone and giving it back (iOS: a call, Siri, an alarm; ADR
    /// 0011). None on the Mac.
    public var interruptions: @Sendable () -> AsyncStream<AudioInterruption>

    /// Without `makeMeetingCapture`, a meeting is `makeCapture`'s audio with a silent Mac.
    public init(
        permission: @escaping @Sendable () -> MicrophoneCapture.Permission,
        requestPermission: @escaping @Sendable () async -> Bool,
        makeCapture: @escaping @Sendable () -> any AudioCapture,
        makeMeetingCapture: (@Sendable () -> any AudioCapture)? = nil,
        canRecordMeetings: Bool = true,
        interruptions: (@Sendable () -> AsyncStream<AudioInterruption>)? = nil
    ) {
        self.interruptions = interruptions ?? { AsyncStream { $0.finish() } }
        self.permission = permission
        self.requestPermission = requestPermission
        self.makeCapture = makeCapture
        self.canRecordMeetings = canRecordMeetings
        self.makeMeetingCapture = makeMeetingCapture
            ?? { MeetingCapture(microphone: makeCapture(), system: FakeAudioCapture(samples: [])) }
    }

    #if os(macOS)
    public static let microphone = AudioInput(
        permission: { MicrophoneCapture.permission },
        requestPermission: { await MicrophoneCapture.requestPermission() },
        makeCapture: { MicrophoneCapture() },
        makeMeetingCapture: { MeetingCapture() })
    #else
    public static let microphone = AudioInput(
        permission: { MicrophoneCapture.permission },
        requestPermission: { await MicrophoneCapture.requestPermission() },
        makeCapture: { MicrophoneCapture() },
        canRecordMeetings: false,
        interruptions: { AudioSession.shared.interruptions() })
    #endif

    /// Plays `samples` as the "microphone", then silence until stopped, or with `repeats` again.
    /// `interruptions`: what the system does to the microphone meanwhile; `refusesResume`:
    /// whether it refuses the microphone when the recording wants to go on.
    public static func fake(
        _ samples: [Float], speed: Double = .infinity, repeats: Bool = false, permitted: Bool = true,
        interruptions: (@Sendable () -> AsyncStream<AudioInterruption>)? = nil,
        refusesResume: @escaping @Sendable () -> Bool = { false }
    ) -> AudioInput {
        AudioInput(
            permission: { permitted ? .granted : .denied },
            requestPermission: { permitted },
            makeCapture: {
                FakeAudioCapture(samples: samples, speed: speed, repeats: repeats, refusesResume: refusesResume)
            },
            interruptions: interruptions)
    }
}

/// The recording being made: what the recording screen shows.
public struct ActiveRecording: Equatable, Sendable {
    public let id: UUID
    public var status = LiveRecording.Status()
    /// Final and live text by segment id.
    public var segments: [UInt64: Segment] = [:]
    /// Why it is paused, if it is.
    public var pause: Pause?
    public var isPaused: Bool { pause != nil }
    /// An online meeting: the microphone and the Mac's sound.
    public var isMeeting = false
    /// For a meeting: whether any sound from the Mac has come in yet.
    public var macSoundHeard: Bool?
    /// A meeting that has gone on for a while without any sound from the Mac: most likely the
    /// permission to record it is missing.
    public var hearsNothingFromTheMac: Bool { isMeeting && macSoundHeard == false && status.duration >= 30 }
    /// Still starting: the speech recognition is made ready and the microphone started (on a
    /// first launch that can take a while). Pause waits for it; Stop cancels it (no microphone).
    public var isStarting = true
    /// Stop was pressed: the last words are being transcribed.
    public var isStopping = false
    /// Made just now (nothing recorded in it before), not an interrupted one continued.
    public var isNew = false
    /// After Stop: how far the last words are transcribed, 0...1.
    public var lastWordsProgress: Double?
    /// After Stop: how far telling the speakers apart is, 0...1.
    public var speakerProgress: Double?
    /// After Stop: how far the step being done is ("Sprekers herkennen…" once it has begun, else
    /// the last words), as the Lock Screen shows it; nil until that is known.
    public var finishingProgress: Double? { speakerProgress ?? lastWordsProgress }
    /// After Stop: how far the whole final pass is (the last words, then the speakers), as the
    /// system's progress for it and the library's row show it: it only goes forward.
    public var overallFinishingProgress: Double? {
        if let speakerProgress { return AppModel.lastWordsShare + (1 - AppModel.lastWordsShare) * speakerProgress }
        return lastWordsProgress.map { AppModel.lastWordsShare * $0 }
    }
    /// Another device of the person that turned out to record too (ADR 0012): both go on.
    public var alsoRecording: String?
    /// After Stop: whether finishing goes on when the person leaves the app (iOS); nil on the Mac.
    public var finishingSupport: BackgroundSupport?
    /// A document given during the recording: how many of its words are used from now on, or
    /// that it could not be read (mockup 8). Gone after a few seconds.
    public var documentNote: DocumentNote?

    public enum Pause: Equatable, Sendable {
        /// "Pauze" (on the record screen or the Lock Screen).
        case person
        /// The system took the microphone for a phone or FaceTime call.
        case call
        /// Another app took the microphone (Siri, an alarm, another recorder).
        case otherApp
        /// The microphone was not there for a while, by no app (an iPad's cover closed).
        case unavailable

        public var byTheSystem: Bool { self != .person }
    }

    public struct DocumentNote: Equatable, Sendable {
        public let id = UUID()
        public let count: Int
        public let name: String
        public let failed: Bool
    }

    /// In time order.
    public var orderedSegments: [Segment] { segments.values.sorted { $0.start < $1.start } }
}

/// The library: recordings, their imports, and the one-time model setup.
@MainActor @Observable
public final class AppModel: Sendable {
    public enum Setup: Equatable {
        /// The models are not on this Mac yet: show the setup screen.
        case needed
        case downloading(SpeechModels.Progress, startedAt: Date)
        case failed(String)
        /// Downloaded. The engines may still be loading; imports wait for them.
        case ready

        public var isDownloading: Bool {
            if case .downloading = self { return true }
            return false
        }
    }

    public private(set) var setup: Setup = .needed
    /// Whether ``start()`` has read the recordings and contexts: files opened before then wait.
    private var libraryLoaded = false
    private var openedEarly: [URL] = []
    /// A recording's link (its Live Activity tapped) opened while the app starts.
    private var linkedEarly: UUID?
    public internal(set) var recordings: [Recording] = []
    /// Progress of the recording being imported, 0...1.
    public private(set) var importProgress: [UUID: Double] = [:]
    /// Segments finished so far, for the recording being imported.
    public private(set) var liveSegments: [UUID: [Segment]] = [:]
    /// Recordings waiting for suggestions or for their word lists' new words, in order (the
    /// first one is being searched while ``suggesting`` is set).
    public internal(set) var suggestionQueue: [UUID] = []
    /// The recording whose suggestions are being looked for.
    public private(set) var suggesting: UUID?
    /// Recordings waiting for their turn (the first one is being imported).
    public private(set) var queue: [UUID] = []
    /// The recording or context shown in the window. New imports are selected, unless
    /// ``selectsNewImports`` is off.
    public var selection: UUID?
    /// Whether an import shows its first recording. Off in the iPhone's stack (ADR 0011): there
    /// the list stays where it is and shows the import's progress in its row. The window's
    /// layout sets it, so it assumes one window, as the iOS app has (v1, ADR 0011).
    public var selectsNewImports = true
    /// The recording being made, if any.
    public internal(set) var active: ActiveRecording?
    /// Recording was refused: the microphone is not allowed (the view explains where to allow it).
    public var microphoneDenied = false
    /// Something went wrong with a recording, for an alert.
    public var recordingError: String?
    /// A document added outside a recording and the sheet could not be read ("Kon … niet
    /// lezen"), for an alert of its own.
    public var documentError: String?
    /// Recording was asked for with little room left on the Mac: ask first
    /// (``startRecording(meeting:context:words:now:anyway:)`` with `anyway`).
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
    let defaults: UserDefaults
    /// For the words of the meeting going on (ADR 0010 section 6).
    let calendar: any CalendarSource
    let models: ModelProvider
    private let input: AudioInput
    let space: DiskSpace
    /// Whether the library is locked against other copies of the app (``libraryInUse``).
    private let exclusive: Bool
    private var libraryLock: LibraryLock?
    var session: LiveRecording?
    private(set) var capture: (any AudioCapture)?
    private var captureTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var interruptionTask: Task<Void, Never>?
    /// The interruption the recording is paused for is over, but it doesn't go on yet.
    private var interruptionOver = false
    /// Tries to go on again after a refusal (``resumeRetries``).
    private(set) var resumeRetry: Task<Void, Never>?
    /// The waits before each new try. Short: iOS suspends the app some 5 s after a call.
    var resumeRetries: [Duration] = [.seconds(1), .seconds(2)]
    /// How long the recording screen shows what was found in a document.
    var documentNoteShownFor: Duration = .seconds(5)
    /// Tells the person that the recording stays paused (iOS: a notification). None on the Mac.
    public var pauseWarning: (any PauseWarning)?
    private static let log = Logger(subsystem: "biz.simplon.notetaker", category: "recording")
    /// Long work that may go on when the person leaves the app (iOS: a
    /// `BGContinuedProcessingTask`, ADR 0011). None on the Mac.
    public var backgroundWork: (any BackgroundWork)?
    /// The final pass of the recording just stopped, for the system's progress.
    private var finishJob: (any BackgroundJob)?
    /// The recording's status outside the app (iOS: its Live Activity on the Lock Screen and in
    /// the Dynamic Island, ADR 0011). None on the Mac.
    public var statusDisplay: (any RecordingStatusDisplay)?
    /// The measuring mode's probe (Debug builds launched with `-Measure YES`, ADR 0011); nil
    /// otherwise, and then nothing is measured.
    var probe: MeasurementProbe?
    #if DEBUG
    /// An unattended measuring run (`-MeasureRun`), started once the library is read.
    var measuringRun: MeasuringRun?
    /// `-FinishInterrupted YES`: interrupted recordings are finished at launch, as "Afronden" does.
    var finishesInterruptedAtStart = false
    /// Tries sync on real devices (`-SyncRun YES`, ``SyncRun``), once the library is read.
    var syncRun: SyncRun?
    /// An unattended measuring run goes on (``MeasuringRun``).
    var isMeasuringUnattended = false
    #endif
    /// iOS: the screen stays on while the models download (mockup 4c), and in a Debug build while
    /// a run nobody touches the phone for goes on (a measuring run, or the kill runs'
    /// `-FinishInterrupted`): locked, the app would be in the background. Not for a recording
    /// made by hand with `-Measure YES`, which is meant to be locked.
    public var keepsScreenOn: Bool {
        #if DEBUG
        if isMeasuringUnattended || (finishesInterruptedAtStart && !queue.isEmpty) { return true }
        #endif
        return setup.isDownloading
    }
    /// How long loading the engines took, from the start of their load (for measurements).
    private(set) var engineLoadSeconds: Double?
    /// What ``statusDisplay`` shows now: it is told only of changes.
    private var shownStatus: ShownStatus?
    /// It was told the recording is over.
    private var statusEnded = false
    /// The recording's first status has come.
    private var statusKnown = false
    /// After Stop: what was still to be transcribed then, in seconds, and how much of it is.
    private var stopBacklog: Double = 0
    /// Stop came while the recording was still starting: no microphone is started.
    private var stopWhenStarted = false
    /// Whoever awaits a Stop that came while it started (Quit on the Mac): resumed once the
    /// recording is over (``clearRecording()``).
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    /// Of the final pass's progress, the part for the last words (then the speakers'), and for
    /// finishing an interrupted recording, the part for transcribing what is left.
    nonisolated static let lastWordsShare = 0.2
    static let transcribingShare = 0.8
    /// How long "De opname is klaar" stays (ADR 0011).
    static let doneShownFor: TimeInterval = 3600
    private var engines: Engines?
    private var engineLoad: Task<Engines, Error>?
    private var worker: Task<Void, Never>?
    var current: (id: UUID, task: Task<Void, Never>)?
    /// Transcripts read so far (see ``transcript(for:)``), updated by edits.
    public private(set) var transcripts: [UUID: Transcript] = [:]
    var saving: Task<Void, Never>?
    /// Sync with the person's other devices (Sync.swift, ADR 0012); nil in a build without it.
    let transport: (any SyncTransport)?
    var sync: LibrarySync?
    public internal(set) var syncStatus = SyncStatus() {
        didSet {
            let new = SyncOutline(syncStatus)
            if new != syncOutline { syncOutline = new }
        }
    }
    /// The part of it that doesn't change with every round. What isn't about the progress itself
    /// goes by this: a view drawn again closes a menu that is open in it.
    private(set) var syncOutline = SyncOutline(SyncStatus())
    var syncDelay: Task<Void, Never>?
    var syncTimer: Task<Void, Never>?
    var accountChanges: Task<Void, Never>?
    /// How long after a change it is sent, with what changes meanwhile.
    var syncAfterChange: Duration = .seconds(2)
    /// How often it is looked for changes while the app is in use.
    var syncEvery: Duration = .seconds(180)
    /// This device, once the library is read.
    public internal(set) var device: RecordingDevice?
    let deviceName: String
    /// Recordings from another device whose sound isn't here yet.
    public internal(set) var missingSound: Set<UUID> = []
    /// Recordings a person is editing right now, and in how many places: what comes in waits.
    var beingEdited: [UUID: Int] = [:]
    /// The check whether another device of the person records nearby (ADR 0012 section 4).
    let presence: (any RecorderPresence)?
    var lookingAround: Task<Void, Never>?
    /// How long another recorder found stops a new recording, and how long is looked at all.
    var firstLook: Duration = .seconds(2)
    var wholeLook: Duration = .seconds(30)
    /// When a recording began, for the others nearby.
    var clock: () -> Date = { .now }
    /// Recording was refused: this device of the person records already, for an alert.
    public var otherRecorder: String?
    /// The recording last started from the sheet "Opname voorbereiden": refused, the sheet comes back.
    var preparedStart: UUID?
    /// Something that is in iCloud is to stay on this device again: asked first (mockup 3).
    public var confirmPrivate: PrivateChoice?
    /// For a move that waits for that answer: it is one undo step, as without the question.
    weak var moveUndo: UndoManager?
    /// Sync is on, but the system doesn't let the app see other devices nearby.
    public internal(set) var localNetworkDenied = false
    /// The contexts, in stored order (see Contexts.swift; the sidebar's order is
    /// ``sidebarContexts``). Never empty after ``start()``.
    public internal(set) var contexts: [RecordingContext] = []
    var savingContexts: Task<Void, Never>?
    /// False when `contexts.json` could not be read at launch: then it is never saved over.
    var contextsWritable = true
    /// "Zoeken in alle opnames" going on, or done (WordChanges.swift).
    public internal(set) var contextSearch: ContextSearch?
    /// Queued recordings whose search also asks the language model (after a transcription).
    var modelSearch: Set<UUID> = []
    /// Recordings whose list changed while they were searched: searched again after (D41).
    var rerun: Set<UUID> = []
    /// The words the running search looks for (D41).
    var searchSnapshot: (id: UUID, merged: [WordListTerm])?
    /// The running search also asks the language model: "Stoppen" lets it finish.
    var searchAsksModel = false
    /// Interrupted recordings being finished, and imports going on: they take new words too.
    var finishing: [UUID: LiveRecording] = [:]
    var feeds: [UUID: VocabularyFeed] = [:]
    /// Passing a changed list to the recording being made, in order.
    var pushingVocabulary: Task<Void, Never>?
    /// The sheet "Opname voorbereiden" or "Woorden en stukken" (Documents.swift), if it is shown.
    public var prepare: PrepareRequest?
    /// A prepared start the low-space alert interrupted: "Toch opnemen" starts it (D34).
    var pendingStart: PrepareDraft?
    /// Documents being read, or read in this session, and the words found in them.
    public internal(set) var documents: [DocumentEntry] = []
    var documentTasks: [UUID: Task<Void, Never>] = [:]
    /// Whose words documents chosen in the file panel go to: the panel is shown while it is set.
    public var addDocumentsRequest: WordTarget?
    /// Changes of `recording.json` made so far (tests: one document is one save).
    var storeUpdates = 0
    /// Sound files to choose: imported at once, or put in a prepared import (the toolbar's
    /// Importeren and the Archief menu, mockups 6 and 13). The library's file panel is shown while
    /// it is set.
    public var importRequest: ImportRequest?
    /// The context to delete, once the person confirms (mockup 10): from the sidebar or the menu.
    public var confirmDeleteContext: UUID?
    /// Whether the calendar's current event gives words to new recordings and meetings
    /// (Settings, mockup 12; off until turned on). Kept in `defaults` under "UseCalendar".
    public internal(set) var useCalendar: Bool
    /// The calendar was turned on, but the Mac did not allow it: Settings says where to allow it.
    public internal(set) var calendarDenied = false
    /// The order the word lists are shown in, a context's and a recording's own. Kept in
    /// `defaults` under "WordOrder".
    public var wordOrder: WordOrder {
        didSet { defaults.set(wordOrder.rawValue, forKey: WordOrder.key) }
    }

    /// `exclusive`: lock the library, so a second copy of the app shows ``libraryInUse`` (the app
    /// does; tests that open a library twice do not). `defaults` keeps the choices made last
    /// (tests pass their own).
    public init(
        store: RecordingStore, models: ModelProvider, input: AudioInput = .microphone, space: DiskSpace = .system,
        exclusive: Bool = false, calendar: any CalendarSource = EventKitCalendar(), defaults: UserDefaults = .standard,
        transport: (any SyncTransport)? = nil, presence: (any RecorderPresence)? = nil,
        deviceName: String = AppModel.systemDeviceName
    ) {
        self.transport = transport
        self.presence = presence
        self.deviceName = deviceName
        self.store = store
        self.models = models
        self.input = input
        self.space = space
        self.exclusive = exclusive
        self.calendar = calendar
        self.defaults = defaults
        useCalendar = defaults.bool(forKey: Self.useCalendarKey)
        wordOrder = defaults.string(forKey: WordOrder.key).flatMap(WordOrder.init(rawValue:)) ?? .added
    }

    /// The app's own folders and the real models. Debug builds launched with
    /// `-FakeMicrophoneFile /path/to/audio` record that file instead of the microphone, and with
    /// `-LibraryFolder /path` keep recordings and contexts there (the models stay where they are;
    /// on iOS a relative path is in the app's Documents, as a device's paths aren't known outside),
    /// with the choices made last (``defaults``) kept apart from the person's. On iOS,
    /// `-EmptyLibrary YES` with it empties that folder first (``MeasureLibrary/empty(_:in:except:)``).
    /// The measuring mode's arguments (`-Measure YES`, `-MeasureRun`, `-FinishInterrupted`, …)
    /// are ``MeasureOptions``'.
    public static func live() -> AppModel {
        #if DEBUG
        let defaults = UserDefaults.standard
        let options = MeasureOptions(defaults)
        let folder = defaults.string(forKey: "LibraryFolder")
        #if os(iOS)
        if defaults.bool(forKey: "EmptyLibrary") {
            do {
                try MeasureLibrary.empty(folder ?? "", in: .documentsDirectory, except: RecordingStore().root.deletingLastPathComponent())
            } catch {
                print("library not emptied: \(error)")
            }
        }
        #endif
        let store = folder.map { path in
            #if os(iOS)
            RecordingStore(baseDirectory: MeasureOptions.resolve(path, in: .documentsDirectory))
            #else
            RecordingStore(baseDirectory: URL(fileURLWithPath: path))
            #endif
        } ?? RecordingStore(syncName: CloudTransport.folderName)
        // The context used last, and the calendar setting: another library's aren't the person's.
        let own = folder != nil || options.run != nil ? UserDefaults(suiteName: "biz.simplon.notetaker.measuring") : nil
        let speech = SpeechModels(encoderComputeUnits: options.computeUnits?.computeUnits)
        var input = AudioInput.microphone
        if let path = defaults.string(forKey: "FakeMicrophoneFile") {
            #if os(iOS)
            input = .playing(MeasureOptions.resolve(path, in: .documentsDirectory))
            #else
            input = .playing(URL(fileURLWithPath: path))
            #endif
        }
        if options.run == .live, let audio = options.audio {
            input = .playing(MeasureOptions.resolve(audio, in: .documentsDirectory), speed: options.speed)
        }
        #if os(iOS)
        if let mode = options.audioSessionMode {
            AudioSession.shared.mode = mode == "measurement" ? .measurement : .default
        }
        #endif
        // A library of its own never syncs with the person's iCloud, and nothing does while
        // measuring. Two copies of the app with the same `-SyncFolder` are two devices of one
        // person, to try sync without iCloud; with `-ICloudZones <prefix>` they are on iCloud
        // itself, in zones of their own (a build signed for it, `make app-run-icloud`).
        let place = { (s: RecordingStore) in s.root.resolvingSymlinksInPath().standardizedFileURL.path }
        let cloud: (any SyncTransport)? = if folder != nil, place(store) == place(RecordingStore()) {
            // The person's own library, given as a folder: no test zones, and no `-SyncRun`.
            nil
        } else if folder != nil {
            if let zones = defaults.string(forKey: "ICloudZones"), !zones.isEmpty {
                CloudTransport.isAvailable ? CloudTransport(zonePrefix: zones) : nil
            } else {
                defaults.string(forKey: "SyncFolder").map { FakeCloud(folder: URL(fileURLWithPath: $0)) }
            }
        } else {
            // Test zones are never for the person's own library.
            options.isOn || defaults.string(forKey: "ICloudZones") != nil ? nil : iCloud()
        }
        let model = AppModel(
            store: store, models: .real(speech), input: input, exclusive: true, defaults: own ?? defaults,
            transport: cloud, presence: cloud == nil ? nil : BonjourPresence(),
            deviceName: defaults.string(forKey: "DeviceName") ?? systemDeviceName)
        let every = defaults.double(forKey: "SyncEvery")
        if every > 0 { model.syncEvery = .seconds(every) }
        model.measure(options, computeUnits: speech.computeUnits)
        if cloud != nil, folder != nil, defaults.bool(forKey: "SyncRun") {
            model.syncRun = SyncRun(library: store.root.deletingLastPathComponent(), model: model)
        }
        return model
        #else
        let cloud = iCloud()
        return AppModel(
            store: RecordingStore(syncName: CloudTransport.folderName), models: .real(SpeechModels()), exclusive: true, transport: cloud,
            presence: cloud == nil ? nil : BonjourPresence())
        #endif
    }

    /// The person's iCloud, in a build signed for it.
    private static func iCloud() -> (any SyncTransport)? {
        CloudTransport.isAvailable ? CloudTransport() : nil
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
        ExportedFile.removeShared()
        recordings = await store.all()
        await loadContexts()
        device = try? await store.device(systemName: deviceName)
        if models.isDownloaded() {
            setup = .ready
            loadEngines(progress: { _ in })
        } else {
            setup = .needed
        }
        for r in recordings where r.state == .importing { enqueue(r.id) }
        #if DEBUG
        // `-FinishInterrupted YES`: "Afronden" without a tap (the kill runs, eval/crash/ios-kill-runs.sh).
        if finishesInterruptedAtStart {
            for r in recordings where r.state == .recording { enqueue(r.id) }
        }
        #endif
        libraryLoaded = true
        startSync()
        let early = openedEarly
        openedEarly = []
        if !early.isEmpty {
            // Opened with the app: into the context used last, and shown.
            await open(early)
        } else if let r = recordings.first(where: { $0.state == .recording }) {
            // An interrupted recording: show it, with the choice to continue or finish it.
            selection = r.id
        }
        if let id = linkedEarly {
            linkedEarly = nil
            show(recording: id)
        }
        #if DEBUG
        syncRun?.start()
        if let run = measuringRun {
            measuringRun = nil
            Task {
                await run.run(self)
                isMeasuringUnattended = false
            }
        }
        #endif
    }

    #if DEBUG
    /// Turns the measuring mode on as `options` ask (nothing when they are off); a run starts
    /// with ``start()``. `documents`: where relative paths start and the report goes.
    func measure(_ options: MeasureOptions, computeUnits: [String: String], documents: URL = .documentsDirectory) {
        finishesInterruptedAtStart = options.finishInterrupted
        guard options.isOn else { return }
        probe = MeasurementProbe(model: self)
        if options.run != nil {
            measuringRun = MeasuringRun(options: options, documents: documents, computeUnits: computeUnits)
            isMeasuringUnattended = true
        }
    }
    #endif

    /// Files the system opens in the app (the Finder's "Open With", the Share sheet or Files on
    /// iOS): imported into the current context. Those opened while the app starts wait until
    /// the library and its contexts are read, so they go into the context used last.
    /// A recording's link (`notetaker://recording/<id>`, from its Live Activity) shows it.
    public func open(_ urls: [URL]) async {
        let files = urls.filter { url in
            guard let id = RecordingLink.recording(in: url) else { return true }
            show(recording: id)
            return false
        }
        guard !files.isEmpty else { return }
        guard libraryLoaded else {
            openedEarly += files
            return
        }
        await importFiles(files)
        #if os(iOS)
        // iOS hands the app its own copy (in its Inbox), which is the app's to delete: the
        // library has its own copy now, and one that could not be added is opened again.
        for url in files where Self.isInbox(url) { try? FileManager.default.removeItem(at: url) }
        #endif
    }

    /// Selects a recording, once the library is read; one that is gone is ignored.
    private func show(recording id: UUID) {
        guard libraryLoaded else {
            linkedEarly = id
            return
        }
        if recording(id) != nil { selection = id }
    }

    #if os(iOS)
    /// Whether `url` is a copy iOS put in the app's Inbox (`Documents/Inbox`, or
    /// `tmp/<bundle id>-Inbox`) when a file was opened in the app.
    static func isInbox(_ url: URL, home: URL = .homeDirectory) -> Bool {
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let home = home.resolvingSymlinksInPath().path + "/"
        return folder.path.hasPrefix(home) && folder.lastPathComponent.hasSuffix("Inbox")
    }
    #endif

    /// Reads the contexts (migrating the word lists of before, once), and gives recordings
    /// without a context the first one (D18).
    private func loadContexts() async {
        let algemeen = String(localized: "Algemeen", bundle: .module)
        do {
            contexts = try await store.contexts(defaultName: algemeen)
        } catch let error as ContextsNotSaved {
            // The words are known but not on disk: keep them, and save them with the next change.
            saveFailed(error)
            contexts = error.contexts
            return
        } catch {
            // contexts.json could not be read and stays as it is.
            saveFailed(error)
            contexts = [RecordingContext(name: algemeen)]
            contextsWritable = false
            return
        }
        // Only recordings without one: an id that is not a context (any more) is left on disk, so
        // restoring a damaged contexts.json brings them back.
        let first = contexts[0].id
        for i in recordings.indices where recordings[i].contextId == nil && recordings[i].isDamaged != true {
            let id = recordings[i].id
            if (try? await store.update(id, { $0.contextId = first })) != nil {
                recordings[i].contextId = first
            }
        }
    }

    /// iOS: the app went away during the download; a failure from then on starts it again once
    /// the app is in front (mockup 4). One for the app, whichever window shows the setup screen.
    var downloadLeftBehind = false

    public func downloadModels() {
        if case .downloading = setup { return }
        if setup == .ready { return }
        let started = Date.now
        setup = .downloading(.init(fraction: 0, stage: .downloading), startedAt: started)
        loadEngines { [weak self] p in
            Task { @MainActor in
                guard let self, case .downloading = self.setup else { return }
                self.setup = .downloading(p, startedAt: started)
            }
        }
        // This attempt's own load: a watcher of an older one never takes it away.
        let load = engineLoad
        Task {
            do {
                guard let load else { throw CancellationError() }
                _ = try await load.value
                setup = .ready
                // Files opened before the models were there.
                for r in recordings where r.state == .importing { enqueue(r.id) }
            } catch {
                // First, so a new attempt started on this failure loads again.
                if engineLoad == load { engineLoad = nil }
                setup = .failed(Self.describe(error))
            }
        }
    }

    private func loadEngines(progress: @escaping @Sendable (SpeechModels.Progress) -> Void) {
        guard engineLoad == nil else { return }
        let models = models
        let began = ContinuousClock.now
        let task = Task {
            let loaded = try await models.load(progress)
            // Before anyone awaiting the load goes on.
            let took = ContinuousClock.now - began
            engineLoadSeconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            return loaded
        }
        engineLoad = task
        Task {
            do {
                engines = try await task.value
            } catch {
                // A later attempt can retry; one that has started its own load keeps it.
                if engineLoad == task { engineLoad = nil }
            }
        }
    }

    /// The speech model's token pieces, once its engines are loaded; none while they load.
    var tokenPieces: [String] { engines?.asr.tokenPieces ?? [] }

    func readyEngines() async throws -> Engines {
        if let engines { return engines }
        if let begun = engineLoad {
            do {
                return try await begun.value
            } catch {
                // Whoever asks while a load is failing gets the same new try as whoever asks after it.
                if engineLoad == begun { engineLoad = nil }
            }
        }
        if engineLoad == nil {
            // Never download behind the setup screen: a file opened before setup stays
            // "importing", and ``downloadModels()`` queues it again. After setup, a load that
            // failed is tried again, also when the models were removed meanwhile.
            guard setup == .ready || models.isDownloaded() else { throw ModelsNotDownloaded() }
            loadEngines(progress: { _ in })
        }
        guard let engineLoad else { throw CancellationError() }
        return try await engineLoad.value
    }

    // MARK: Library

    /// Adds the files to the library and transcribes them one after another, in `context` (else
    /// the current one) with its language and words, plus `words` of their own.
    /// Returns the new recordings' ids.
    @discardableResult
    public func importFiles(_ urls: [URL], context: UUID? = nil, words: [WordListTerm] = []) async -> [UUID] {
        await addImports(urls, context: context, words: words, created: { _ in })
    }

    /// ``importFiles(_:context:words:)``; `created` is called for each recording as it is added,
    /// before it is transcribed.
    func addImports(
        _ urls: [URL], context: UUID?, words: [WordListTerm], created: (UUID) -> Void
    ) async -> [UUID] {
        let context = context.flatMap(self.context) ?? currentContext
        let words = WordListTerm.merged([words])
        let applied = WordListTerm.merged([words, context.terms])
        if !urls.isEmpty { defaults.set(context.id.uuidString, forKey: Self.lastContextKey) }
        var added: [UUID] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if await !roomToImport(url) {
                recordingError = String(localized: "Er is niet genoeg ruimte op deze Mac om „\(url.lastPathComponent)” toe te voegen.", bundle: .module)
                continue
            }
            guard let recording = try? await store.add(
                copying: url, context: context.id, language: context.language, words: words, applied: applied,
                device: device)
            else {
                recordingError = String(localized: "„\(url.lastPathComponent)” kan niet worden toegevoegd.", bundle: .module)
                continue
            }
            recordings.insert(recording, at: 0)
            added.append(recording.id)
            created(recording.id)
            enqueue(recording.id)
        }
        recordings.sort { $0.createdAt > $1.createdAt }
        if selectsNewImports, let first = added.first { selection = first }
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
        edited(id) { $0.title = title }
        let action = String(localized: "Naam wijzigen", bundle: .module)
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.rename(id, to: old, undo: undo) }
        }
        undo?.setActionName(action)
    }

    /// Moves the recording to the Trash (stopping its import first), and with sync also on the
    /// person's other devices.
    public func delete(_ id: UUID) async {
        await remove(id, elsewhere: false)
        syncSoon()
    }

    /// `elsewhere`: it was deleted on another device.
    func remove(_ id: UUID, elsewhere: Bool) async {
        // Kept on this device: then the others keep theirs.
        let isPrivate = recording(id).flatMap { LibrarySync.syncs($0, in: contexts) } == false
        queue.removeAll { $0 == id }
        if suggestionQueue.contains(id) {
            suggestionQueue.removeAll { $0 == id }
            suggestionLeft(id)
        }
        rerun.remove(id)
        modelSearch.remove(id)
        targetDeleted(.recording(id))
        if selection == id { selection = nil }
        if current?.id == id { current?.task.cancel() }
        recordings.removeAll { $0.id == id }
        transcripts[id] = nil
        liveSegments[id] = nil
        importProgress[id] = nil
        missingSound.remove(id)
        ExportedFile.removeShared()
        do {
            try await store.delete(id, elsewhere: elsewhere, isPrivate: isPrivate)
        } catch {
            saveFailed(error)
        }
    }

    public func retry(_ id: UUID) async {
        guard var r = recording(id), r.state == .failed else { return }
        r.state = .importing
        r.failure = nil
        replace(r)
        _ = try? await store.save(r)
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
        _ id: UUID, speaker: UInt32, to name: String, force: Bool = false, seen: Transcript? = nil,
        undo: UndoManager? = nil
    ) async -> UInt32? {
        guard let t = await transcript(for: id) else { return nil }
        if !force, let other = transcriptSpeakerNamed(transcript: seen ?? t, name: name, except: speaker) { return other }
        await edit(id, seen: seen, undo: undo, action: String(localized: "Naam geven", bundle: .module)) {
            transcriptRenameSpeaker(transcript: $0, id: $1(speaker), name: name)
        }
        return nil
    }

    /// Everything `from` says becomes `into`'s (two names for one person).
    public func mergeSpeakers(
        _ id: UUID, from: UInt32, into: UInt32, seen: Transcript? = nil, undo: UndoManager? = nil
    ) async {
        await edit(id, seen: seen, undo: undo, action: String(localized: "Sprekers samenvoegen", bundle: .module)) {
            transcriptMergeSpeakers(transcript: $0, from: $1(from), into: $1(into))
        }
    }

    /// Gives a paragraph to another speaker, or to a new one (`nil`).
    public func setSpeaker(
        _ id: UUID, of paragraph: Paragraph, to speaker: UInt32?, seen: Transcript? = nil, undo: UndoManager? = nil
    ) async {
        await edit(id, seen: seen, undo: undo, action: String(localized: "Andere spreker", bundle: .module)) { t, now in
            transcriptSetSpeaker(
                transcript: t, start: paragraph.start, end: paragraph.end,
                speaker: speaker.map(now) ?? transcriptNewSpeakerId(transcript: t))
        }
    }

    /// Gives selected words (by place among all words) to another speaker, or to a new one
    /// (`nil`): where they start or end inside a sentence, it is split.
    public func giveWords(
        _ id: UUID, first: UInt32, count: UInt32, to speaker: UInt32?, seen: Transcript? = nil, undo: UndoManager? = nil
    ) async {
        await edit(id, seen: seen, undo: undo, action: String(localized: "Andere spreker", bundle: .module)) {
            transcriptGiveWords(transcript: $0, first: first, count: count, speaker: speaker.map($1))
        }
    }

    /// A person's choice about speakers. `seen`: the text they chose in. Another device may have
    /// changed it since (iOS doesn't say that a menu is open), so that words are elsewhere and a
    /// speaker's number is someone else's: the change is made in what was seen, and merged.
    /// `change` gets the number that a speaker of then has now.
    private func edit(
        _ id: UUID, seen: Transcript?, undo: UndoManager?, action: String,
        _ change: (Transcript, _ now: (UInt32) -> UInt32) -> Transcript
    ) async {
        await edit(id, undo: undo, action: action) { old in
            guard let seen, seen != old else { return change(old, { $0 }) }
            let (base, numbers) = seen.numbered(as: old)
            return transcriptMerge(base: base, mine: change(base) { numbers[$0] ?? $0 }, theirs: old, prefer: .mine)
        }
    }

    /// Changes a stored transcript, saves it, and makes the change undoable.
    func edit(_ id: UUID, undo: UndoManager?, action: String, _ change: (Transcript) -> Transcript) async {
        guard let old = await transcript(for: id) else { return }
        let new = change(old)
        guard new != old else { return }
        replaceTranscript(id, with: new, undo: undo, action: action)
    }

    /// Shows `new` at once and registers the way back (synchronously, so undo and redo pair up);
    /// saves happen in the order made. `byPerson`: not a search of the app's own, which doesn't
    /// count as an edit (ADR 0012).
    func replaceTranscript(
        _ id: UUID, with new: Transcript, undo: UndoManager?, action: String, byPerson: Bool = true
    ) {
        guard let old = transcripts[id] else { return }
        transcripts[id] = new
        let store = store
        inOrder { try await store.saveTranscript(new, for: id) }
        if byPerson { edited(id) { _ in } }
        undo?.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.takeBack(id, from: old, to: new, undo: undo, action: action) }
        }
        undo?.setActionName(action)
        syncSoon()
    }

    /// Undoes the change from `old` to `new` in the transcript as it is now: what came after it,
    /// from this device or another, stays (ADR 0012 section 6).
    private func takeBack(_ id: UUID, from old: Transcript, to new: Transcript, undo: UndoManager?, action: String) {
        guard let now = transcripts[id] else { return }
        replaceTranscript(
            id, with: transcriptMerge(base: new, mine: now, theirs: old, prefer: .mine), undo: undo, action: action)
    }

    /// Shows a transcript changed by sync; it is saved with the recording.
    func show(_ transcript: Transcript, for id: UUID) { transcripts[id] = transcript }

    /// Does a save after those before it. One that fails is said so.
    @discardableResult
    func inOrder(_ save: @escaping @Sendable () async throws -> Void) -> Task<Void, any Error> {
        let previous = saving
        let task = Task {
            await previous?.value
            try await save()
        }
        saving = Task { [weak self] in
            do { try await task.value } catch { self?.saveFailed(error) }
        }
        return task
    }

    func saveFailed(_ error: Error) {
        saveError = String(
            localized: "Een wijziging kon niet worden bewaard. Misschien is er te weinig ruimte op deze Mac.", bundle: .module)
    }

    /// An export was not written (the disk is full, or the file is gone).
    func exportFailed(_ error: Error) {
        guard (error as? CocoaError)?.code != .userCancelled else { return }
        saveError = String(
            localized: "Het bestand kon niet worden bewaard. Misschien is er te weinig ruimte op de schijf.", bundle: .module)
    }

    /// Waits until every edit is on disk.
    public func saved() async {
        await saving?.value
        await savingContexts?.value
    }

    // MARK: Menus and settings

    /// What the library's file panel for sound files is for.
    public enum ImportRequest: Equatable, Sendable {
        /// "Importeren…": the files are imported at once, into the current context.
        case now
        /// "Import voorbereiden…": the files go into the sheet first (``prepareImport(_:)``).
        case prepare
    }

    /// The recording "Woorden…" and the menu's "Stukken toevoegen…" are for: the one being
    /// recorded, else the chosen one (the one on screen, as its own "Woorden…" button), else,
    /// with no recording chosen, the one being imported or finished.
    var wordsTarget: UUID? {
        if let active { return active.id }
        if let id = selection, let r = recording(id) { return r.isDamaged == true ? nil : id }
        if let id = queue.first, recording(id) != nil { return id }
        return nil
    }

    /// The library is on screen, with no sheet: not during the one-time setup or in a second
    /// copy of the app, where the sheet and the file panel can't be shown.
    private var libraryShown: Bool { prepare == nil && setup == .ready && !libraryInUse }

    /// "Woorden…" (⌘E) can open the sheet: during a recording or an import, or with a recording
    /// chosen, while the library is shown with no sheet.
    public var canEditWords: Bool { libraryShown && wordsTarget != nil }

    /// The menu's "Stukken toevoegen…" can open the file panel: as "Woorden…", or for the context
    /// whose page is shown.
    public var canChooseDocuments: Bool {
        canEditWords || (libraryShown && selection.flatMap(context) != nil)
    }

    /// "Woorden…": the sheet "Woorden en stukken" for ``wordsTarget``.
    public func editWords() {
        guard canEditWords, let id = wordsTarget else { return }
        prepare = .words(id)
    }

    /// The menu's "Stukken toevoegen…": the documents file panel, for the same recording as
    /// "Woorden…", else for the context whose page is shown.
    public func chooseDocuments() {
        if canEditWords, let id = wordsTarget {
            addDocumentsRequest = .recording(id)
        } else if canChooseDocuments, let id = selection {
            addDocumentsRequest = .context(id)
        }
    }

    /// Settings' "Agenda gebruiken". Turning it on asks the Mac for access to
    /// the calendar (the system asks the person once); without it the setting stays off and
    /// ``calendarDenied`` says where to allow it.
    public func setUseCalendar(_ on: Bool) async {
        if on, calendar.access != .granted {
            guard await calendar.requestAccess() else {
                calendarDenied = true
                storeUseCalendar(false)
                return
            }
        }
        calendarDenied = false
        storeUseCalendar(on)
    }

    /// For Settings when it is shown (and when the app comes back to the front, from System
    /// Settings say): access taken away since it was turned on turns it off, with the same note
    /// as a refusal. Access reset to "not asked yet" turns it off without the note, so turning it
    /// on asks again; a switch that is on always means the calendar is read.
    public func checkCalendarAccess() {
        let access = calendar.access
        if useCalendar, access != .granted {
            calendarDenied = access == .denied
            storeUseCalendar(false)
        } else if access == .granted {
            calendarDenied = false
        }
    }

    private func storeUseCalendar(_ on: Bool) {
        useCalendar = on
        defaults.set(on, forKey: Self.useCalendarKey)
    }

    // MARK: About and the self-test (the iOS settings, mockup 5a)

    /// Bytes the speech models take on disk, measured off the main actor; nil when unknown.
    public func modelsSize() async -> Int64? {
        await models.diskUsage()
    }

    /// The self-test runs the speech core flat out: not next to a recording being made or
    /// finished.
    public var canRunSelfTest: Bool { active == nil }

    // MARK: Recording

    public var canRecord: Bool { setup == .ready && active == nil }

    /// Whether "Vergadering opnemen" is offered at all (not on iOS, ADR 0011).
    public var canRecordMeetings: Bool { input.canRecordMeetings }

    /// A recording interrupted by a quit or crash: neither being recorded nor being finished.
    public func isInterrupted(_ recording: Recording) -> Bool {
        recording.state == .recording && active?.id != recording.id && !queue.contains(recording.id)
    }

    /// Starts a new recording from the microphone, or with `meeting` an online meeting on this Mac
    /// (the microphone and the Mac's sound), in `context` (else the current one) with its language
    /// and words, plus `words` of its own. With little room left on the Mac it asks first
    /// (``lowSpaceWarning``); `anyway` is the answer, which starts a prepared recording the
    /// question interrupted (D34). Every recording, a meeting or not, gets the words of the
    /// calendar's current event, if that is on (D29, widened by ADR 0011: a phone on the table
    /// records meetings too). Returns the new recording's id.
    @discardableResult
    public func startRecording(
        meeting: Bool = false, context: UUID? = nil, words: [WordListTerm] = [], now: Date = .now,
        anyway: Bool = false
    ) async -> UUID? {
        if anyway, context == nil, words.isEmpty, let draft = pendingStart {
            return await start(draft, anyway: true, now: now).first
        }
        cancelPendingStart()
        return await makeRecording(meeting: meeting, context: context, words: words, now: now, anyway: anyway) { id in
            addInvitation(to: .recording(id))
        }
    }

    /// ``startRecording(meeting:context:words:now:anyway:)``; `created` is called once the
    /// recording is added, before its audio comes in.
    func makeRecording(
        meeting: Bool, context: UUID?, words: [WordListTerm], now: Date, anyway: Bool, created: (UUID) -> Void
    ) async -> UUID? {
        lowSpaceForMeeting = meeting
        let context = context.flatMap(self.context) ?? currentContext
        guard canRecord, roomToRecord(anyway: anyway), await microphoneAllowed() else { return nil }
        do {
            let when = now.formatted(.dateTime.day().month().hour().minute())
            let title = meeting
                ? String(localized: "Vergadering \(when)", bundle: .module)
                : String(localized: "Opname \(when)", bundle: .module)
            let words = WordListTerm.merged([words])
            defaults.set(context.id.uuidString, forKey: Self.lastContextKey)
            let recording = try await store.addRecording(
                title: title, context: context.id, language: context.language, words: words,
                applied: WordListTerm.merged([words, context.terms]), source: meeting ? .meeting : .microphone,
                device: device, now: now)
            recordings.insert(recording, at: 0)
            selection = recording.id
            created(recording.id)
            // Stopped before the microphone started: it is gone again.
            guard try await record(recording, new: true) else { return nil }
            return recording.id
        } catch {
            if stopWhenStarted, let id = active?.id {
                // It failed to start after a Stop: gone as if stopped in time, with no error.
                await cancelStart(id, new: true)
            } else {
                fail(error)
            }
            return nil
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
        await endOpenStretch(of: id)
        do {
            try await record(recording, new: false)
        } catch {
            if stopWhenStarted {
                // It failed to start after a Stop: interrupted as it was, with no error.
                await cancelStart(id, new: false)
            } else {
                fail(error)
            }
        }
    }

    /// How long a recording's audio on disk is (`audio-16k.f32`: 16 kHz mono 32-bit floats),
    /// for an interrupted one, which has no duration yet; nil without it. Read off the main actor.
    public func recordedLength(of id: UUID) async -> Double? {
        let url = store.analysisURL(for: id)
        return await Task.detached { Self.recordedLength(at: url) }.value
    }

    nonisolated static func recordedLength(at url: URL) -> Double? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.seekToEnd() else { return nil }
        return Double(bytes) / Double(MemoryLayout<Float>.size * 16_000)
    }

    /// Transcribes the rest of an interrupted recording and makes it ready, without recording more.
    public func finishInterrupted(_ id: UUID) {
        guard let recording = recording(id), isInterrupted(recording) else { return }
        enqueue(id)
    }

    public func pauseRecording() {
        // Not before the capture has started: it would record while shown paused.
        guard capture != nil, active?.isStopping == false, active?.isPaused == false else { return }
        capture?.pause()
        active?.pause = .person
        endStretch()
        showStatus()
        probe?.note("pause", for: active?.id)
    }

    public func resumeRecording() {
        guard capture != nil, active?.isStopping == false, active?.isPaused == true else { return }
        do {
            try capture?.resume()
            resumed()
        } catch {
            Self.logRefusal(error)
            recordingError = String(localized: "De microfoon kan niet verder opnemen.", bundle: .module)
        }
    }

    /// Resumes without an alert if the microphone can't start (iOS may refuse it to an app in
    /// the background): then it stays paused, and the record screen says why.
    private func resumeQuietly() -> Bool {
        guard capture != nil, active?.isStopping == false, active?.isPaused == true else { return false }
        do {
            try capture?.resume()
        } catch {
            Self.logRefusal(error)
            probe?.note("resume_refused", for: active?.id)
            return false
        }
        resumed()
        return true
    }

    private func resumed() {
        endInterruption()
        active?.pause = nil
        beginStretch()
        // Another device may have started meanwhile (a paused iPhone can't be seen).
        lookAround(refusing: false)
        showStatus()
        probe?.note("resume", for: active?.id)
    }

    /// Nothing is left to do after an interruption: the recording goes on or stops, or the next
    /// interruption has begun.
    private func endInterruption() {
        interruptionOver = false
        resumeRetry?.cancel()
        resumeRetry = nil
        if let id = active?.id { pauseWarning?.clear(for: id) }
    }

    /// Why iOS refused, in the device's log: nothing about the recording itself.
    private static func logRefusal(_ error: Error) {
        let error = error as NSError
        log.error("The microphone can't go on: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
    }

    /// The app came to the front (iOS): a recording that iOS paused, and that could not go on in
    /// the background when the interruption was over, goes on now.
    public func resumeAfterInterruption() {
        guard interruptionOver, active?.pause?.byTheSystem == true else { return }
        _ = resumeQuietly()
    }

    /// The Lock Screen's and the Dynamic Island's buttons (`RecordingControls`, ADR 0011).
    /// Whether it worked: a resume that didn't brings the app to the foreground to try there.
    public func perform(_ action: RecordingAction) async -> Bool {
        guard let current = active, !current.isStopping else { return false }
        switch action {
        case .pause:
            pauseRecording()
            return active?.isPaused == true
        case .resume:
            // Already going on (the card was behind): done, no need to open the app.
            if current.pause == nil { return true }
            return resumeQuietly()
        case .resumeInApp:
            // The app has come to the front for it: now a refusal is said.
            if current.pause == nil { return true }
            resumeRecording()
            return active?.isPaused == false
        case .stop:
            // Not awaited: the final pass takes minutes, longer than a button may.
            Task { await stopRecording() }
            return true
        }
    }

    /// The system took the microphone (iOS: a call, Siri, an alarm), or gave it back (ADR 0011).
    /// It pauses like "Pauze"; afterwards it goes on by itself if the system advises so. If it
    /// doesn't, or refuses the microphone, the person is warned, and the recording waits for
    /// "Verder opnemen" or for the app to be opened. A pause of the person's own stays theirs.
    func interrupted(_ interruption: AudioInterruption) {
        guard let current = active, !current.isStopping else { return }
        switch interruption {
        case .began(let cause):
            Self.log.notice("The system took the microphone: \(String(describing: cause), privacy: .public)")
            endInterruption()
            let pause: ActiveRecording.Pause = switch cause {
            case .call: .call
            case .otherApp: .otherApp
            case .unavailable: .unavailable
            }
            if current.pause == nil {
                capture?.pause()
                endStretch()
            } else if !(current.pause?.byTheSystem == true && (pause == .call || current.pause == .unavailable)) {
                // Paused already: only a call learnt of late says better why, or the system's own
                // word after a pause the capture found by itself (`.unavailable`).
                return
            }
            active?.pause = pause
            showStatus()
            probe?.note("interruption", for: current.id)
        case .ended(let shouldResume):
            Self.log.notice("The interruption is over; resume: \(shouldResume, privacy: .public)")
            probe?.note("interruption_end", for: current.id)
            guard current.pause?.byTheSystem == true else { return }
            endInterruption()
            interruptionOver = true
            if shouldResume, resumeQuietly() { return }
            // Before the new tries: the app may be suspended before they are done.
            pauseWarning?.warn(byCall: current.pause == .call, for: current.id)
            if shouldResume { retryResuming() }
        }
    }

    /// The microphone may come free only a moment after the system says so.
    private func retryResuming() {
        resumeRetry = Task { [weak self, resumeRetries] in
            for wait in resumeRetries {
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self, self.interruptionOver else { return }
                if self.resumeQuietly() { return }
            }
        }
    }

    /// Puts the recording being made on disk now, not at its next checkpoint (iOS: going to the
    /// background, a memory warning; ADR 0011).
    public func syncRecording() async {
        try? await session?.sync()
    }

    /// Stops recording and waits for the last words to be transcribed. While it is still starting
    /// (``ActiveRecording/isStarting``), the microphone is not started: a new recording goes as
    /// if it never was, a continued one stays interrupted; this waits for that.
    public func stopRecording() async {
        guard let id = active?.id else { return }
        guard active?.isStopping == false else {
            // A second Stop (a Quit after Stop) while the start is still made ready waits too.
            if stopWhenStarted { await withCheckedContinuation { stopWaiters.append($0) } }
            return
        }
        active?.isStopping = true
        endInterruption()
        endStretch()
        stopLookingAround()
        probe?.note("stop", for: id)
        #if os(iOS)
        // The record screen closes and the transcript opens (ADR 0011), also after something
        // else was shown meanwhile (a file opened in the app) or a Stop on the Lock Screen. While
        // it starts, a new recording is about to go: its context shows, not its page.
        if active?.isStarting == false {
            selection = id
        } else if active?.isNew == true, let recording = recording(id) {
            selection = context(of: recording).id
        }
        #endif
        // From now on, while the app may still be in front: the page says the person can leave
        // (ADR 0011), also while a start that is stopped is still made ready.
        finishJob = backgroundWork?.begin(
            title: String(localized: "Opname afronden", bundle: .module),
            subtitle: String(localized: "Laatste woorden uitschrijven…", bundle: .module))
        finishJob?.onSupport { [weak self] in self?.finishingSupport($0, for: id) }
        guard session != nil, capture != nil else {
            stopWhenStarted = true
            await withCheckedContinuation { stopWaiters.append($0) }
            return
        }
        await finishRecording(id)
    }

    /// The system lets the final pass go on in the background, or it stands still from now on:
    /// then the Lock Screen says so instead of a progress that doesn't move, and a notification.
    private func finishingSupport(_ support: BackgroundSupport, for id: UUID) {
        guard active?.id == id, active?.isStopping == true else { return }
        active?.finishingSupport = support
        if support == .over {
            Self.log.notice("Finishing stands still until the app is opened")
            probe?.note("finishing_waits", for: id)
            // Not once it is done (only the last progress is still being shown).
            if !statusEnded { pauseWarning?.warnUnfinished(for: id) }
        } else {
            pauseWarning?.clear(for: id)
        }
        showStatus()
    }

    /// The final pass after Stop: the last words, the speakers, the playback file.
    private func finishRecording(_ id: UUID) async {
        guard active?.id == id, let session else { return }
        stopBacklog = active?.status.backlog ?? 0
        active?.lastWordsProgress = nil
        showStatus()
        capture?.stop()
        await captureTask?.value
        var finished = false
        do {
            let done = try await session.finish()
            if let probe { probe.record(stats: await session.stats(), for: id) }
            replace(done)
            transcripts[id] = nil
            findSuggestionsAfterwards(id)
            finished = true
            endStatus(.done(duration: done.duration), for: id, dismissAfter: Self.doneShownFor)
        } catch {
            endStatus(nil, for: id, dismissAfter: 0)
            // The audio and journal are on disk: it shows as interrupted and can be finished later.
            recordingError = String(localized: "De opname is bewaard, maar nog niet helemaal uitgeschreven.", bundle: .module)
        }
        await eventTask?.value
        probe?.end(id, finished ? "ready" : "failed")
        let job = finishJob
        finishJob = nil
        clearRecording()
        await syncBeforeEnding(job, success: finished, for: id)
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

    /// Records into `recording`, `new` (made just now, nothing recorded yet) or continued.
    /// Returns false when a Stop came while it started (``cancelStart(_:new:)``).
    @discardableResult
    private func record(_ recording: Recording, new: Bool) async throws -> Bool {
        let id = recording.id
        let meeting = recording.source == .meeting
        active = ActiveRecording(id: id, isMeeting: meeting)
        active?.isNew = new
        let engines = try await readyEngines()
        if stopWhenStarted {
            await cancelStart(id, new: new)
            return false
        }
        // The words as they are now: after an interruption they may have changed (ADR 0010).
        let words = merged(for: self.recording(id) ?? recording)
        let session = try await LiveRecording.open(
            recording, store: store, engines: engines, mode: .record, space: space, vocabulary: words)
        self.session = session
        if let now = self.recording(id), merged(for: now) != words { pushVocabulary(id) }
        for segment in await session.transcript().segments { active?.segments[segment.id] = segment }
        // The last chance for a Stop before the microphone: nothing is awaited after this.
        if stopWhenStarted {
            await cancelStart(id, new: new)
            return false
        }
        let capture = meeting ? input.makeMeetingCapture() : input.makeCapture()
        // Before the capture makes the session active: an interruption right away is seen too.
        let interruptions = input.interruptions()
        interruptionTask = Task { [weak self] in
            for await interruption in interruptions { self?.interrupted(interruption) }
        }
        let stream = try capture.start()
        self.capture = capture
        active?.isStarting = false
        beginStretch()
        lookAround(refusing: true)
        preparePauseWarning()
        probe?.begin(id, kind: .recording)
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
        return true
    }

    /// A Stop came while the recording started: the microphone is not started. A new recording
    /// goes as if it never was; a continued one stays interrupted, as it was before.
    private func cancelStart(_ id: UUID, new: Bool) async {
        // Nothing more is written to it: a crash's state, which is where it was.
        await session?.abandon()
        probe?.end(id, "stopped")
        finishJob?.end(success: true)
        finishJob = nil
        // Not in the Trash: nothing was recorded. Gone from disk before a Quit waiting for it goes on.
        if new { try? FileManager.default.removeItem(at: store.folder(for: id)) }
        clearRecording()
        // Right away, so it never shows as interrupted: out of the list, the selection off it.
        // Nor on the other devices: they never had it.
        if new { await remove(id, elsewhere: true) }
    }

    /// Another device of the person records already (ADR 0012): this recording, just begun, stops
    /// as if it never was, and the refusal says where.
    func refuse(_ id: UUID, because name: String) async {
        guard let current = active, current.id == id, !current.isStopping, let capture else { return }
        active?.isStopping = true
        // A Quit meanwhile waits until it is gone, as after a Stop while it started.
        stopWhenStarted = true
        endInterruption()
        capture.stop()
        await captureTask?.value
        if shownStatus != nil { endStatus(nil, for: id, dismissAfter: 0) }
        if !current.isNew { await endOpenStretch(of: id) }
        if current.isNew, preparedStart == id { keepPrepared(of: id, meeting: current.isMeeting) }
        await cancelStart(id, new: current.isNew)
        otherRecorder = name
    }

    private func apply(_ event: LiveRecording.Event) {
        switch event {
        case .status(let status):
            active?.status = status
            statusKnown = true
            if let probe, let id = active?.id { probe.status(status, for: id) }
            if active?.isMeeting == true { active?.macSoundHeard = capture?.macSoundHeard }
            if active?.isStopping == true {
                // After Stop: what was left when it stopped, transcribed.
                let left = stopBacklog > 0 ? 1 - status.backlog / stopBacklog : 1
                active?.lastWordsProgress = min(1, max(0, left))
                finishJob?.update(
                    subtitle: String(localized: "Laatste woorden uitschrijven…", bundle: .module),
                    progress: active?.overallFinishingProgress)
            }
            // The first one, with the time recorded before (an interrupted recording continued).
            showStatus()
        case .speakers(let p):
            let first = active?.speakerProgress == nil
            active?.speakerProgress = p
            if first { probe?.note("speakers", for: active?.id) }
            finishJob?.update(
                subtitle: String(localized: "Sprekers herkennen…", bundle: .module),
                progress: active?.overallFinishingProgress)
            showStatus()
        case .transcript(.speakersUpdated): break
        // The speakers of every segment, one by one: the finished transcript has them in a moment.
        case .transcript(.updated) where active?.speakerProgress != nil: break
        case .transcript(.updated(let segment)), .transcript(.finalized(let segment)):
            active?.segments[segment.id] = segment
        case .transcript(.removed(let id)): active?.segments[id] = nil
        case .failed:
            recordingError = String(localized: "Het uitschrijven is gestopt. De opname zelf gaat door.", bundle: .module)
        }
    }

    private func fail(_ error: Error) {
        capture?.stop()
        if let id = active?.id { probe?.end(id, "failed") }
        if let id = active?.id, shownStatus != nil { endStatus(nil, for: id, dismissAfter: 0) }
        clearRecording()
        recordingError = String(localized: "Opnemen is niet gelukt.", bundle: .module)
    }

    /// Tells ``statusDisplay`` what the recording being made does, if that changed: recording,
    /// paused (by a call?), or the final pass (its step, and how far in whole 5 %). The time is a
    /// timer from the time recorded, so it needs no updates of its own.
    private func showStatus(now: Date = .now) {
        // Not before the first status: until then the time recorded (of a continued recording,
        // too) isn't known, and the Lock Screen would count from 0:00.
        guard let display = statusDisplay, let current = active, statusKnown, !statusEnded else { return }
        let status: RecordingStatus
        if current.isStopping, current.finishingSupport == .over {
            status = .finishing(.waitsForApp, progress: nil, now: now)
        } else if current.isStopping {
            let step: RecordingStatus.Step = current.speakerProgress == nil ? .lastWords : .speakers
            let progress = (step == .speakers ? current.speakerProgress : current.lastWordsProgress)
                .map { ($0 * 20).rounded(.down) / 20 }
            status = .finishing(step, progress: progress, now: now)
        } else if let pause = current.pause {
            status = .paused(elapsed: current.status.duration, byCall: pause == .call, now: now)
        } else {
            status = .recording(elapsed: current.status.duration, now: now)
        }
        let shown = ShownStatus(
            id: current.id, phase: status.phase, byCall: status.pausedByCall, step: status.step,
            progress: status.progress)
        guard shown != shownStatus else { return }
        shownStatus = shown
        display.show(status, for: current.id)
    }

    /// The status outside the app is over: nothing is shown after this (a late event would
    /// start a new Live Activity that nothing ends).
    private func endStatus(_ status: RecordingStatus?, for id: UUID, dismissAfter: TimeInterval) {
        statusEnded = true
        pauseWarning?.clear(for: id)
        statusDisplay?.end(status, for: id, dismissAfter: dismissAfter)
    }

    /// Shows the recording's status again, as it is now (iOS: the app came to the front, where a
    /// Live Activity that could not be made in the background can be).
    public func refreshRecordingStatus() {
        // Only what was shown already: before the first status the time recorded isn't known.
        guard shownStatus != nil else { return }
        shownStatus = nil
        showStatus()
    }

    private struct ShownStatus: Equatable {
        let id: UUID
        let phase: RecordingStatus.Phase
        let byCall: Bool
        let step: RecordingStatus.Step?
        let progress: Double?
    }

    /// The first recording asks whether it may warn, not when it has to.
    private func preparePauseWarning() {
        #if DEBUG
        if isMeasuringUnattended { return } // nobody there to answer
        #endif
        pauseWarning?.prepare()
    }

    private func clearRecording() {
        endInterruption()
        stopLookingAround()
        stopWhenStarted = false
        // A failed start or finish: the system's progress ends too.
        finishJob?.end(success: false)
        finishJob = nil
        shownStatus = nil
        statusEnded = false
        statusKnown = false
        active = nil
        session = nil
        capture = nil
        captureTask = nil
        eventTask = nil
        interruptionTask?.cancel()
        interruptionTask = nil
        // What waited for the recording to be over: sounds, and searches that need them.
        syncSoon()
        searchReceived()
        let waiters = stopWaiters
        stopWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Import queue

    private func enqueue(_ id: UUID) {
        guard !queue.contains(id) else { return }
        queue.append(id)
        wakeWorker()
    }

    /// Starts working through the queues, unless that is going on.
    func wakeWorker() {
        endWaitForSync()
        if worker == nil {
            worker = Task { await drain() }
        }
    }

    /// The worker waiting until everything is sent (iOS), and which of its waits that is.
    private var waitForSync: (number: Int, waiter: CheckedContinuation<Void, Never>)?
    private var syncWaits = 0

    /// Sends what there is, but waits for that only until there is something else to do: all the
    /// sounds of a library can take hours.
    private func sendUntilWoken() async {
        syncWaits += 1
        let number = syncWaits
        await withCheckedContinuation { waiter in
            waitForSync = (number, waiter)
            Task {
                await syncNow()
                if waitForSync?.number == number { endWaitForSync() }
            }
        }
    }

    private func endWaitForSync() {
        waitForSync?.waiter.resume()
        waitForSync = nil
    }

    /// Transcribes what is queued, then looks for suggestions, one recording at a time.
    private func drain() async {
        let hold = backgroundWork?.hold()
        defer { hold?.end(success: true) }
        var sent = false
        while true {
            if let id = queue.first {
                if let recording = recording(id) {
                    let task = Task {
                        if recording.state == .recording { await runFinish(recording) } else { await runImport(recording) }
                    }
                    current = (id, task)
                    await task.value
                    current = nil
                    sent = false
                }
                queue.removeAll { $0 == id }
            } else if let id = suggestionQueue.first {
                endHandedOver()
                searchSnapshot = nil
                // Taken here, so a model search asked for while it runs makes another run.
                let withModel = modelSearch.remove(id) != nil
                searchAsksModel = withModel
                let task = Task { await runSuggestions(id, withModel: withModel) }
                current = (id, task)
                suggesting = id
                await task.value
                suggesting = nil
                current = nil
                searchSnapshot = nil
                searchAsksModel = false
                if suggestionQueue.contains(id) {
                    suggestionQueue.removeAll { $0 == id }
                    suggestionLeft(id)
                }
                // Words added (or the model asked for) while it was searched: once more, next,
                // since only the recording opened or just made asks for that (D40, D41).
                if rerun.remove(id) != nil, recording(id) != nil { suggestionQueue.insert(id, at: 0) }
            } else if handedOver != nil, !sent, syncStatus.isOn {
                // iOS lets the app go on for as long as the last job lasts: also to send it.
                sent = true
                await sendUntilWoken()
            } else {
                break
            }
        }
        endHandedOver()
        worker = nil
    }

    /// The last import's or final pass's job, ended only once the next one has begun (or the
    /// queue is done), so one is held all the way through the queue (iOS: the next can't be
    /// begun with the app in the background).
    private struct HandedOver {
        let job: any BackgroundJob
        let success: Bool
    }

    private var handedOver: HandedOver?

    /// A job's work is done: it ends when the next one has begun.
    private func handOver(_ job: (any BackgroundJob)?, success: Bool) {
        endHandedOver()
        if let job { handedOver = HandedOver(job: job, success: success) }
    }

    /// The job before `job` ends; `job` may take over what kept the app running for it.
    private func passHandedOver(to job: (any BackgroundJob)?) {
        guard let job, let previous = handedOver else { return endHandedOver() }
        handedOver = nil
        job.takeOver(from: previous.job, success: previous.success)
    }

    private func endHandedOver() {
        handedOver?.job.end(success: handedOver?.success ?? false)
        handedOver = nil
    }

    // MARK: Suggestions

    /// Whether there are suggestions at all: looked for after every recording and import, and a
    /// changed word list searched for in finished recordings (ADR 0007, 0010). Off on iOS in v1
    /// (ADR 0011): nothing shows them there yet, so no battery goes to them, and the views leave
    /// out what makes or shows them.
    public var showsSuggestions = true

    private func findSuggestionsAfterwards(_ id: UUID) {
        if showsSuggestions { findSuggestions(id) }
    }

    /// Looks for suggestions in a finished recording, in the background (after any
    /// transcription), also with the language model. Done after every recording and import,
    /// before other recordings waiting (D40).
    public func findSuggestions(_ id: UUID) {
        // First, so a recording already waiting is also looked at with the model.
        modelSearch.insert(id)
        if suggesting == id {
            rerun.insert(id)
            return
        }
        queueSuggestions(id, first: true)
    }

    /// Whether suggestions for this recording are made with the language model, or only for
    /// names: the model must speak its language.
    public func canSuggestWords(for recording: Recording) -> Bool {
        models.languageModel.isAvailable(for: recording.spokenLanguage)
    }

    /// Looks for the words of its lists that the transcript is not up to date with (ADR 0010
    /// section 2) and, when asked for, for the language model's suggestions (ADR 0007). Then
    /// the transcript is up to date with the words it looked for.
    private func runSuggestions(_ id: UUID, withModel: Bool) async {
        // If the transcript changes meanwhile (a fix), look again.
        for _ in 0..<3 {
            guard recording(id)?.state == .ready, let old = await transcript(for: id),
                  let r = recording(id), r.state == .ready, r.isDamaged != true
            else { return }
            // What it is looked for with; words added from here on are looked for after (D41).
            let snapshot = merged(for: r)
            searchSnapshot = (id, snapshot)
            let terms = WordListSearches.terms(
                merged: snapshot, applied: r.applied ?? [], midway: r.midway ?? [], source: suggestionSource(for: r))
            do {
                var new = old
                var found = 0
                // Nothing to look for (words added midway and taken away again): no engines.
                if !terms.isEmpty || withModel {
                    let engines = try await readyEngines()
                    let audio = try await analysisAudio(for: r)
                    if !terms.isEmpty {
                        let result = try await WordListSearches.find(
                            old, terms: terms, language: r.spokenLanguage, audio: audio, asr: engines.asr)
                        new = result.transcript
                        found = result.found
                    }
                    if withModel {
                        new = try await Suggestions.find(
                            new, terms: snapshot.map(\.term), audio: audio, asr: engines.asr,
                            model: models.languageModel, language: r.spokenLanguage
                        ).transcript
                    }
                }
                guard transcripts[id] == old else { continue }
                if new != old { replaceTranscript(id, with: new, undo: nil, action: "", byPerson: false) }
                if withModel { markSuggested(id) }
                searched(id, snapshot: snapshot, found: found)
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
        updateSpoken(id)
    }

    /// Ignores a suggestion: it is not made again. One undo step.
    public func dismissSuggestion(_ id: UUID, suggestion: UInt32, undo: UndoManager? = nil) async {
        await edit(id, undo: undo, action: String(localized: "Suggestie negeren", bundle: .module)) {
            Suggestions.dismiss($0, id: suggestion)
        }
    }

    private func runImport(_ recording: Recording) async {
        let id = recording.id
        // Words changed while it is imported are used from then on (ADR 0010).
        let feed = VocabularyFeed(merged(for: self.recording(id) ?? recording))
        feeds[id] = feed
        defer { feeds[id] = nil }
        var job: (any BackgroundJob)?
        defer { handOver(job, success: self.recording(id)?.state == .ready) }
        let working = String(localized: "Wordt uitgeschreven", bundle: .module)
        // Before the engines load (that takes a while at launch), unless they can't yet.
        if setup == .ready || models.isDownloaded() {
            job = backgroundWork?.begin(
                title: String(localized: "Geluidsbestand uitschrijven", bundle: .module), subtitle: working)
        }
        // The one before ends once this one keeps the app running.
        await job?.started()
        passHandedOver(to: job)
        let timing = probe.map { _ in ImportTimingBox() }
        var onTiming: (@Sendable (RecordingImport.Timing) -> Void)?
        if let timing { onTiming = { @Sendable times in timing.value = times } }
        do {
            let engines = try await readyEngines()
            probe?.begin(id, kind: .importing)
            importProgress[id] = 0
            liveSegments[id] = []
            for try await event in RecordingImport.run(
                recording, store: store, engines: engines, vocabulary: feed, timing: onTiming) {
                switch event {
                case .progress(let p):
                    importProgress[id] = p
                    job?.update(subtitle: working, progress: p)
                case .transcript(.finalized(let segment)): liveSegments[id, default: []].append(segment)
                case .transcript: break
                case .finished(let r):
                    replace(r)
                    if r.state == .ready { findSuggestionsAfterwards(id) }
                }
            }
        } catch is CancellationError {
            // Deleted, or the app is quitting: it stays "importing" and resumes next launch.
        } catch is ModelsNotDownloaded {
            // Opened before setup: it stays "importing" until the models are there.
        } catch {
            probe?.record(error: error, for: id)
            if let stored = await store.all().first(where: { $0.id == id }) { replace(stored) }
        }
        if let probe {
            if let times = timing?.value { probe.record(timing: times, for: id) }
            probe.end(id, Self.outcome(of: self.recording(id)))
        }
        importProgress[id] = nil
        liveSegments[id] = nil
    }

    /// How a measured job ended (``MeasurementProbe``).
    private static func outcome(of recording: Recording?) -> String {
        switch recording?.state {
        case .ready: "ready"
        case .failed: "failed"
        default: "stopped"
        }
    }

    /// Finishes an interrupted recording, with progress like an import.
    private func runFinish(_ recording: Recording) async {
        let id = recording.id
        var job: (any BackgroundJob)?
        defer { handOver(job, success: self.recording(id)?.state == .ready) }
        let working = String(localized: "Wordt uitgeschreven", bundle: .module)
        // Before the engines load (that takes a while at launch), unless they can't yet.
        if setup == .ready || models.isDownloaded() {
            job = backgroundWork?.begin(title: String(localized: "Opname afronden", bundle: .module), subtitle: working)
        }
        // The one before ends once this one keeps the app running.
        await job?.started()
        passHandedOver(to: job)
        await endOpenStretch(of: id)
        do {
            let engines = try await readyEngines()
            let words = merged(for: self.recording(id) ?? recording)
            let session = try await LiveRecording.open(
                recording, store: store, engines: engines, mode: .finish, vocabulary: words)
            probe?.begin(id, kind: .finishing)
            finishing[id] = session
            defer { finishing[id] = nil }
            if let now = self.recording(id), merged(for: now) != words { pushVocabulary(id) }
            importProgress[id] = 0
            liveSegments[id] = await session.transcript().segments
            let progressJob = job
            let events = Task {
                for await event in session.events {
                    switch event {
                    case .status(let s) where s.duration > 0:
                        let p = Self.transcribingShare * (1 - s.backlog / s.duration)
                        importProgress[id] = p
                        progressJob?.update(subtitle: working, progress: p)
                    case .speakers(let p):
                        if probe?.track(id)?.phase == nil { probe?.note("speakers", for: id) }
                        let total = Self.transcribingShare + (1 - Self.transcribingShare) * p
                        importProgress[id] = total
                        progressJob?.update(subtitle: String(localized: "Sprekers herkennen…", bundle: .module), progress: total)
                    case .transcript(.finalized(let segment)): liveSegments[id, default: []].append(segment)
                    default: break
                    }
                }
            }
            replace(try await session.finish())
            if let probe { probe.record(stats: await session.stats(), for: id) }
            await events.value
            findSuggestionsAfterwards(id)
        } catch is CancellationError {
            // Deleted, or the app is quitting: it stays interrupted, to be finished later.
        } catch {
            recordingError = String(localized: "Het afronden is niet gelukt. Probeer het later opnieuw.", bundle: .module)
        }
        probe?.end(id, Self.outcome(of: self.recording(id)))
        importProgress[id] = nil
        liveSegments[id] = nil
    }

    /// Puts in what an import, a recording or the store returned. What is the person's stays
    /// (``Recording/keepPersonsChoices(of:)``): a change may still be on its way to disk.
    private func replace(_ r: Recording) {
        guard let i = recordings.firstIndex(where: { $0.id == r.id }) else { return }
        var r = r
        r.keepPersonsChoices(of: recordings[i])
        recordings[i] = r
        if r.state == .ready { syncSoon() }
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
    /// Plays `file` at `speed` × real time as the "microphone" (Debug builds: checking the
    /// recording screens without speaking, and measuring runs). Launch with
    /// `-FakeMicrophoneFile /path/to/audio`, or `-MeasureRun live` (``MeasureOptions``).
    public static func playing(_ file: URL, speed: Double = 1) -> AudioInput {
        AudioInput(
            permission: { .granted }, requestPermission: { true },
            makeCapture: { FilePlaybackCapture(file: file, speed: speed) },
            canRecordMeetings: AudioInput.microphone.canRecordMeetings)
    }
}

/// Decodes a file, then delivers it like ``FakeAudioCapture`` at `speed` × real time.
final class FilePlaybackCapture: AudioCapture, @unchecked Sendable {
    private let file: URL
    private let speed: Double
    private let lock = NSLock()
    private var inner: FakeAudioCapture?
    private var task: Task<Void, Never>?

    init(file: URL, speed: Double = 1) {
        self.file = file
        self.speed = speed
    }

    func start() throws -> AsyncThrowingStream<[Float], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
        let file = file, speed = speed
        let task = Task { [weak self] in
            do {
                let raw = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".f32")
                defer { try? FileManager.default.removeItem(at: raw) }
                try await AudioDecoder.decode(file, to: raw)
                // Read from the file as it is played: a real microphone holds no audio in
                // memory, and a measuring run counts the app's memory.
                let inner = FakeAudioCapture(audio: try RawAudioFile(url: raw), speed: speed)
                self?.lock.withLock { self?.inner = inner }
                for try await chunk in try inner.start() { continuation.yield(chunk) }
                continuation.finish()
            } catch {
                // Stopped while the file was still being decoded: not an error of the microphone.
                continuation.finish(throwing: Task.isCancelled ? nil : error)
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

/// The speech models are not downloaded yet, and setup has not been started.
struct ModelsNotDownloaded: Error {}

/// An import's timing, handed over from the import's own task (measurements).
final class ImportTimingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RecordingImport.Timing?
    var value: RecordingImport.Timing? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

#if os(iOS)
extension AppModel {
    /// The recording on the Lock Screen and in the Dynamic Island, with Pause and Stop (ADR 0011).
    /// Once, when the app starts.
    public func showRecordingsOutsideTheApp() {
        statusDisplay = RecordingActivityController()
        RecordingControls.handler = { [weak self] action in
            await self?.perform(action) ?? false
        }
    }
}
#endif
