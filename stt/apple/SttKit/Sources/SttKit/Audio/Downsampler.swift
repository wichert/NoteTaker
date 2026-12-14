import AVFoundation

/// A device's audio (any rate, any channels, Float32) in, 16 kHz mono out: the channels are
/// averaged into one, then resampled. Used by the microphone and the Mac's sound alike.
///
/// Keeps the resampler's state between calls, so call it from one thread at a time.
final class Downsampler {
    static let target = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    let sampleRate: Double
    private let mono: AVAudioFormat
    private let converter: AVAudioConverter

    init?(sampleRate: Double) {
        guard sampleRate > 0,
              let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: mono, to: Self.target)
        else { return nil }
        self.sampleRate = sampleRate
        self.mono = mono
        self.converter = converter
    }

    /// Averages all channels of `list` (Float32; each buffer interleaved or not) into one and
    /// converts `frames` frames of it. `buffers` limits it to that many buffers from the end of
    /// the list (nil: all of them).
    func convert(_ list: UnsafePointer<AudioBufferList>, frames: Int, lastBuffers buffers: Int? = nil) -> [Float] {
        guard frames > 0, let down = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(frames))
        else { return [] }
        let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let used = all.suffix(buffers ?? all.count)
        let out = down.floatChannelData![0]
        out.initialize(repeating: 0, count: frames)
        var channels = 0
        for buffer in used {
            let count = Int(buffer.mNumberChannels)
            guard count > 0, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let available = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * count)
            for i in 0..<min(frames, available) {
                var sum: Float = 0
                for c in 0..<count { sum += data[i * count + c] }
                out[i] += sum
            }
            channels += count
        }
        guard channels > 0 else { return [] }
        let scale = 1 / Float(channels)
        for i in 0..<frames { out[i] *= scale }
        down.frameLength = AVAudioFrameCount(frames)
        return resample(down)
    }

    private func resample(_ down: AVAudioPCMBuffer) -> [Float] {
        let capacity = AVAudioFrameCount(Double(down.frameLength) * 16_000 / sampleRate) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: Self.target, frameCapacity: capacity) else { return [] }
        var given = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return down
        }
        guard error == nil, converted.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength)))
    }
}
