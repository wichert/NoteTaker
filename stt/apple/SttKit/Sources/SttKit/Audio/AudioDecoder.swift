import AVFoundation
import Foundation

public enum AudioDecoderError: Error, LocalizedError, Equatable {
    case noAudio
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .noAudio: String(localized: "Dit bestand bevat geen geluid.", bundle: .module)
        case .unreadable: String(localized: "Dit bestand kan niet worden gelezen.", bundle: .module)
        }
    }
}

/// Turns any audio or video file AVFoundation reads (m4a, mp3, wav, aac, caf, mp4, mov, …) into the
/// 16 kHz mono Float32 the engines use, written as a raw file for ``MappedAudioFile``. Several audio
/// tracks are mixed into one.
public enum AudioDecoder {
    public static let sampleRate = 16_000.0

    /// Length of the file in seconds.
    public static func duration(of url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw AudioDecoderError.noAudio }
        return try await asset.load(.duration).seconds
    }

    /// Decodes `url` into `destination` and returns the number of samples written.
    /// `progress` gets values in 0...1.
    @discardableResult
    public static func decode(
        _ url: URL, to destination: URL, progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw AudioDecoderError.noAudio }
        let total = try await asset.load(.duration).seconds

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw AudioDecoderError.unreadable(error.localizedDescription)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        // One track (nearly every file) is converted on its own. Only several tracks go through the
        // mix output, which downmixes them: it renders with an offline audio queue, and several of
        // those at once can wait on each other forever (seen on CI's virtual Macs).
        let output: AVAssetReaderOutput =
            tracks.count == 1
            ? AVAssetReaderTrackOutput(track: tracks[0], outputSettings: settings)
            : AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        guard reader.canAdd(output) else { throw AudioDecoderError.unreadable("output") }
        let provider = reader.outputProvider(for: output)
        do { try reader.start() } catch { throw AudioDecoderError.unreadable(error.localizedDescription) }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        var written = 0
        var lastReported = -1.0
        while let ready = try await provider.next() {
            try Task.checkCancellation()
            let data = try ready.withUnsafeSampleBuffer { buffer -> Data? in
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
                let length = CMBlockBufferGetDataLength(block)
                var data = Data(count: length)
                let status = data.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { throw AudioDecoderError.unreadable("block \(status)") }
                return data
            }
            guard let data else { continue }
            try file.write(contentsOf: data)
            written += data.count / MemoryLayout<Float>.size
            let done = total > 0 ? min(1, Double(written) / sampleRate / total) : 0
            if done - lastReported >= 0.01 {
                lastReported = done
                progress(done)
            }
        }
        if reader.status == .failed {
            throw AudioDecoderError.unreadable(reader.error?.localizedDescription ?? "read")
        }
        guard written > 0 else { throw AudioDecoderError.noAudio }
        progress(1)
        return written
    }
}
