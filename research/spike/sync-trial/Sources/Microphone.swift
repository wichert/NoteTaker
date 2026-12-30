import AVFoundation

/// Keeps the microphone on, as a recording does, so an iPhone's app goes on with the screen
/// locked. The sound is thrown away.
@MainActor
final class Microphone {
    private let engine = AVAudioEngine()

    static var permission: String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: "granted"
        case .denied: "denied"
        case .undetermined: "not asked"
        @unknown default: "unknown"
        }
    }

    func start() async throws {
        guard await AVAudioApplication.requestRecordPermission() else { throw CocoaError(.userCancelled) }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        Self.listen(engine.inputNode)
        try engine.start()
    }

    /// Off the main actor: the tap is called on the audio thread.
    private nonisolated static func listen(_ input: AVAudioInputNode) {
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { _, _ in }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false)
        #endif
    }
}
