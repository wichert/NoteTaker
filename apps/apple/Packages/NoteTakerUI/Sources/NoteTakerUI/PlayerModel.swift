import AVFoundation
import Observation

/// Plays a recording's original audio and reports the time for highlighting.
@MainActor @Observable
final class PlayerModel {
    private(set) var time: Double = 0
    private(set) var isPlaying = false
    /// Whether playback has been started at least once (only then is a sentence highlighted).
    private(set) var hasStarted = false
    /// Length in seconds. Follows the recording; read from the file while that is still unknown.
    var duration: Double
    private let player: AVPlayer
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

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
            MainActor.assumeIsolated { self?.isPlaying = false }
        }
        if duration <= 0, let asset = player.currentItem?.asset {
            Task { [weak self] in
                guard let length = try? await asset.load(.duration).seconds, length.isFinite else { return }
                if let self, self.duration <= 0 { self.duration = length }
            }
        }
    }

    isolated deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = seconds
        isPlaying = player.timeControlStatus != .paused
    }

    func toggle() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0 && time >= duration - 0.05 { seek(to: 0) }
            play()
        }
    }

    func play(from seconds: Double) {
        seek(to: seconds)
        play()
    }

    func seek(to seconds: Double) {
        let t = duration > 0 ? max(0, min(seconds, duration)) : max(0, seconds)
        time = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    private func play() {
        hasStarted = true
        player.play()
        isPlaying = true
    }
}
