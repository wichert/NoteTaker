#if os(iOS)
import AVFoundation
import Testing
@testable import SttKit

/// Taking the microphone back after an interruption (ADR 0011). Whether iOS allows it to an app
/// in the background can only be tried on a phone (docs/release/base-iphone.md).
struct AudioSessionTests {
    private func error(_ code: AVAudioSession.ErrorCode) -> NSError {
        NSError(domain: NSOSStatusErrorDomain, code: code.rawValue)
    }

    @Test func inFrontItKeepsTheSoundForItself() throws {
        var steps: [String] = []
        let shared = try AudioSession.activate({ steps.append("activate") }, sharing: { steps.append("share") })
        #expect(!shared)
        #expect(steps == ["activate"])
    }

    @Test func inTheBackgroundItSharesTheSound() throws {
        var steps: [String] = []
        let shared = try AudioSession.activate({
            steps.append("activate")
            if !steps.contains("share") { throw error(.cannotInterruptOthers) }
        }, sharing: { steps.append("share") })
        #expect(shared)
        #expect(steps == ["activate", "share", "activate"])
    }

    @Test func duringACallItIsNotForced() {
        var steps: [String] = []
        #expect(throws: NSError.self) {
            try AudioSession.activate({
                steps.append("activate")
                throw error(.insufficientPriority)
            }, sharing: { steps.append("share") })
        }
        #expect(steps == ["activate"])
    }
}
#endif
