import Foundation

/// How far sync is, for the settings.
public struct SyncStatus: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case off
        /// `left`: recordings still to be sent; 0 while only looking.
        case busy(left: Int)
        case upToDate(Date)
        case signedOut
        case offline
        case full
        /// Something else went wrong; it is tried again.
        case failed
    }

    /// Why sync went off by itself. Nothing is sent until the person turns it on again.
    public enum Stopped: String, Codable, Sendable {
        /// The app's data in iCloud was deleted.
        case dataDeleted
        case otherAccount
    }

    public var phase = Phase.off
    public var stopped: Stopped?
    /// Another device has a newer version of the app: some of its changes can't be read here.
    public var needsUpdate = false
    /// Recordings that sync but whose text or sound isn't in iCloud yet.
    public var unsent: Set<UUID> = []
    /// Recordings and contexts of which there is a copy in iCloud, also while sync is off here.
    public var copies: Set<UUID> = []
    /// Recordings from another device whose sound isn't here yet.
    public var awaitingSound: Set<UUID> = []
    /// Contexts that came from another device.
    public var receivedContexts: Set<UUID> = []
    /// When iCloud asked to wait: not before then.
    public var retryAt: Date?
    /// The key the person's devices share, for the check who records.
    public var key: Data?

    public init() {}
    public var isOn: Bool { phase != .off }
}

/// The library as the app has it open. The app shows changes before they are on disk, so what
/// comes in is merged with what it shows, in one go on the main actor.
@MainActor
public protocol SyncedLibrary: AnyObject, Sendable {
    /// Whether `contexts.json` could be read: without it nothing says what may leave the device.
    var canSync: Bool { get }
    /// A recording is being made: no sound is fetched or made.
    var isRecording: Bool { get }
    /// Also the ones being recorded or imported.
    var recordings: [Recording] { get }
    var contexts: [RecordingContext] { get }

    /// Waits until every change made so far is on disk (or failed to be saved).
    func saved() async

    /// Changes the contexts as they are now. Returns once that is on disk, or throws.
    func changeContexts(_ change: @Sendable (inout [RecordingContext]) -> Void) async throws

    /// Changes a finished recording and its transcript as they are now. Returns once that is on
    /// disk, or throws. Nil without a change: a person is editing it, or it can't be read.
    func changeRecording<Result: Sendable>(
        _ id: UUID, _ change: @Sendable (inout Recording, inout Transcript) -> Result
    ) async throws -> Result?

    /// A recording from another device is in the library's folder now.
    func added(_ recording: Recording)
    /// Another device deleted it: it goes here too. False when a person is editing it.
    func removeDeletedElsewhere(_ id: UUID) async throws -> Bool
    func soundArrived(for id: UUID)
    func show(_ status: SyncStatus)
}
