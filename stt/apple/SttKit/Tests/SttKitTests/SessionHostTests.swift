import Testing
@testable import SttKit

struct SessionHostTests {
    /// The same synthetic 10 minutes and fake engine as `stt-eval roundtrip --minutes 10`, so the
    /// Swift host must produce exactly what the Rust host does (88 final segments, 907 words; see stt-core synthetic_round_trip_reference).
    @Test func roundTripMatchesRustHost() async throws {
        let audio = syntheticAudio(seconds: 600, seed: 42)
        var finals: [Segment] = []
        for try await event in SessionHost.transcribe(audio, asr: FakeAsrEngine()) {
            if case .finalized(let segment) = event { finals.append(segment) }
        }
        #expect(finals.count == 88)
        #expect(finals.flatMap(\.sentences).map(\.words.count).reduce(0, +) == 907)
        #expect(zip(finals, finals.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    @Test func silenceGivesNoSegments() async throws {
        let host = try SessionHost(asr: FakeAsrEngine())
        var events = try await host.push([Float](repeating: 0, count: 16_000 * 5))
        events += try await host.finish()
        #expect(events.isEmpty)
        #expect(await host.stats.jobs == 0)
    }
}
