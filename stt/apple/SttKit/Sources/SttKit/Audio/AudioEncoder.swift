import AVFoundation

/// Turns a recording's 16 kHz analysis audio into a compact file for playback and sharing.
public enum AudioEncoder {
    /// Writes `source` as AAC in an MPEG-4 file (`.m4a`): 16 kHz mono at 32 kbit/s, about 14 MB an
    /// hour. Replaces `destination` if it exists.
    public static func encodeAAC(_ source: any AudioSource, to destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        removeUnfinished(in: folder)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let file = try AVAudioFile(
            forWriting: temporary, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let step = 160_000
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(step))!
        var at = 0
        while at < source.sampleCount {
            let samples = try source.read(at..<min(at + step, source.sampleCount))
            samples.withUnsafeBufferPointer { p in
                buffer.floatChannelData![0].update(from: p.baseAddress!, count: p.count)
            }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            try file.write(from: buffer)
            at += samples.count
        }
        file.close()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    /// Removes what an encode stopped by a crash left: its hidden temporary file.
    static func removeUnfinished(in folder: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(".") && name.hasSuffix(".m4a") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
