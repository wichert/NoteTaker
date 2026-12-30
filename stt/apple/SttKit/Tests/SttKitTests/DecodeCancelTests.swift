import AVFoundation
import Foundation
import Testing
@testable import SttKit

struct DecodeCancelTests {
    /// Deleting a recording that is being imported cancels its decode, and the queue waits for that.
    /// Stopping the reader from another thread while it was asked for the next buffer hung about one
    /// in a hundred, so this cancels at many moments. The limit is only there for a test that hangs
    /// itself: next to all the other tests, this took almost 2 minutes on CI.
    @Test(.timeLimit(.minutes(15))) func aCancelledDecodeAlwaysEnds() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SttKitCancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wav = folder.appendingPathComponent("ten-minutes.wav")
        try writeTenMinutes(to: wav)

        var hung = 0, cancelled = 0
        for i in 0..<240 {
            let end = End()
            let decode = Task {
                do {
                    try await AudioDecoder.decode(wav, to: folder.appendingPathComponent("\(i).f32"))
                    end.set(.whole)
                } catch {
                    end.set(.cancelled)
                }
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(i).f32"))
            }
            try await Task.sleep(for: .microseconds(i * 250))
            decode.cancel()
            // Not `await decode.value`: one that hangs would hang the test too. One that hangs never
            // ends, so a minute or more tells it from one that waits for a busy machine.
            for _ in 0..<6_000 where end.value == nil { try await Task.sleep(for: .milliseconds(10)) }
            if end.value == nil { hung += 1 }
            if end.value == .cancelled { cancelled += 1 }
            if hung > 0 { break }
        }
        #expect(hung == 0)
        #expect(cancelled > 0)
    }

    private func writeTenMinutes(to url: URL) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ])
        let minute = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960_000))
        minute.frameLength = 960_000
        for _ in 0..<10 { try file.write(from: minute) }
    }

    private final class End: @unchecked Sendable {
        enum How { case whole, cancelled }
        private let lock = NSLock()
        private var how: How?
        var value: How? { lock.withLock { how } }
        func set(_ new: How) { lock.withLock { how = new } }
    }
}
