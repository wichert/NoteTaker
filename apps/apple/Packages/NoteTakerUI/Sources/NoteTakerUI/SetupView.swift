import SttKit
import SwiftUI

/// First launch: download speech recognition once (mockup 5).
struct SetupView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            Text("Notulist klaarmaken", bundle: .module)
                .font(.title2.weight(.medium))
            Text("Dit gebeurt één keer. Daarna werkt alles zonder internet, en je opnames verlaten je Mac nooit.", bundle: .module)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .padding(.bottom, 8)
            content
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        switch model.setup {
        case .downloading(let p, let started):
            VStack(spacing: 6) {
                ProgressView(value: p.fraction).frame(width: 320)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(status(p, started: started, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        case .failed(let message):
            VStack(spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Button { model.downloadModels() } label: { Text("Opnieuw proberen", bundle: .module) }
                    .buttonStyle(.borderedProminent)
            }
        default:
            VStack(spacing: 8) {
                Button { model.downloadModels() } label: {
                    Text("Spraakherkenning downloaden", bundle: .module).padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("Ongeveer 0,5 GB", bundle: .module)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func status(_ p: SpeechModels.Progress, started: Date, now: Date) -> String {
        if p.stage == .preparing {
            return String(localized: "Voorbereiden op deze Mac…", bundle: .module)
        }
        let elapsed = now.timeIntervalSince(started)
        guard p.fraction > 0.05, elapsed > 3 else {
            return String(localized: "Spraakherkenning downloaden…", bundle: .module)
        }
        let remaining = elapsed * (1 - p.fraction) / p.fraction
        if remaining < 60 {
            return String(localized: "Spraakherkenning downloaden · nog minder dan een minuut", bundle: .module)
        }
        let minutes = Int((remaining / 60).rounded())
        return String(localized: "Spraakherkenning downloaden · nog ongeveer \(minutes) min", bundle: .module)
    }
}

#Preview {
    SetupView(model: AppModel(store: RecordingStore(), models: .fake))
}
