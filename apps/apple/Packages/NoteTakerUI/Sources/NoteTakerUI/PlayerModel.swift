import AVFoundation
import SttKit
import Observation

/// Plays a recording's original audio and reports the time for highlighting.
@MainActor @Observable
final class PlayerModel {
    private(set) var time: Double = 0
    private(set) var isPlaying = false
    /// Playing has begun a use of the audio session, not yet ended.
    private var holdsSession = false
    /// Whether playback has been started at least once (only then is a sentence highlighted).
    private(set) var hasStarted = false
    /// The snippet being listened to (a suggestion's words), until it ends or playback stops.
    private(set) var snippet: Snippet?
    /// Length in seconds. Follows the recording; read from the file while that is still unknown.
    var duration: Double
    private let player: AVPlayer
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var snippetObserver: Any?

    /// A few words to listen to, with a little of what is said around them.
    struct Snippet: Equatable {
        /// Tells snippets apart (a suggestion's id).
        let id: UInt32
        /// The words, by place among all the transcript's words.
        let words: Range<Int>
        let start: Double
        let end: Double

        /// Seconds played before and after the words.
        static let margin = 1.0
    }

    init(url: URL, duration: Double) {
        self.duration = duration
        player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 20), queue: .main
        ) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopped()
                self?.endSnippet()
            }
        }
        if duration <= 0, let asset = player.currentItem?.asset {
            Task { [weak self] in
                guard let length = try? await asset.load(.duration).seconds, length.isFinite else { return }
                if let self, self.duration <= 0 { self.duration = length }
            }
        }
    }

    isolated deinit {
        if holdsSession { AudioSession.shared.end(.playback) }
        if let observer { player.removeTimeObserver(observer) }
        if let snippetObserver { player.removeTimeObserver(snippetObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = seconds
        // The player stopped by itself (a call, headphones taken out, the end): let go of the
        // session too. Only `play()` starts it.
        if isPlaying, player.timeControlStatus == .paused { stopped() }
    }

    func toggle() {
        endSnippet()
        if isPlaying {
            player.pause()
            stopped()
        } else {
            if duration > 0 && time >= duration - 0.05 { move(to: 0) }
            play()
        }
    }

    func play(from seconds: Double) {
        endSnippet()
        move(to: seconds)
        play()
    }

    func seek(to seconds: Double) {
        endSnippet()
        move(to: seconds)
    }

    func pause() {
        endSnippet()
        player.pause()
        stopped()
    }

    /// Whether this snippet is being listened to.
    func isPlaying(_ id: UInt32) -> Bool { snippet?.id == id }

    /// Plays a snippet and stops after it; for the snippet being played, stops it.
    func listen(to snippet: Snippet) {
        if isPlaying(snippet.id) {
            pause()
            return
        }
        endSnippet()
        move(to: max(0, snippet.start - Snippet.margin))
        // Crossed while playing, not by seeking.
        let stop = CMTime(seconds: snippet.end + Snippet.margin, preferredTimescale: 600)
        snippetObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: stop)], queue: .main) {
            [weak self] in
            MainActor.assumeIsolated { self?.snippetEnded() }
        }
        self.snippet = snippet
        play()
    }

    /// The snippet has been played to its end.
    func snippetEnded() {
        guard snippet != nil else { return }
        pause()
    }

    private func endSnippet() {
        if let snippetObserver { player.removeTimeObserver(snippetObserver) }
        snippetObserver = nil
        snippet = nil
    }

    private func move(to seconds: Double) {
        let t = duration > 0 ? max(0, min(seconds, duration)) : max(0, seconds)
        time = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func play() {
        hasStarted = true
        // iOS: the app's audio session, through the loudspeaker (ADR 0011).
        if !holdsSession { holdsSession = (try? AudioSession.shared.begin(.playback)) != nil }
        player.play()
        isPlaying = true
    }

    private func stopped() {
        if holdsSession { AudioSession.shared.end(.playback) }
        holdsSession = false
        isPlaying = false
    }
}
