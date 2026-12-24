#if os(iOS)
import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// The recording on the Lock Screen and in the Dynamic Island (ADR 0011, mockups 2e–2h). It shows
/// whether it records, and for how long, then the final pass, then that it is done: never a title,
/// a context or the text. A tap opens the recording (`RecordingLink`). The widget extension's
/// bundle only lists it.
public struct RecordingLiveActivity: Widget {
    public init() {}

    public var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            LockScreenView(status: context.state)
                .widgetURL(RecordingLink.url(for: context.attributes.recordingID))
        } dynamicIsland: { context in
            let status = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    AppName().font(.subheadline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    ExpandedTrailing(status: status)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedBottom(status: status)
                }
            } compactLeading: {
                CompactLeading(status: status)
            } compactTrailing: {
                CompactTrailing(status: status)
            } minimal: {
                Minimal(status: status)
            }
            .widgetURL(RecordingLink.url(for: context.attributes.recordingID))
            .keylineTint(status.phase == .recording ? Palette.red : nil)
        }
    }
}

// MARK: - The Lock Screen (and the banner on an iPhone without a Dynamic Island)

struct LockScreenView: View {
    let status: RecordingStatus

    var body: some View {
        // iOS cuts a Lock Screen activity off at 160 pt: one row fewer for a call (beside the
        // name, not under the timer), and the text no larger than xLarge.
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                AppName().font(.subheadline.weight(.semibold))
                if status.phase == .paused && status.pausedByCall {
                    Spacer(minLength: 0)
                    Text("Gepauzeerd tijdens een gesprek", bundle: .module)
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            switch status.phase {
            case .recording, .paused:
                HStack(spacing: 10) {
                    Dot(status: status, size: 10)
                    RecordingTimer(status: status)
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(status.phase == .paused ? Palette.dimmed : .white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    StateName(status: status)
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                }
                .padding(.top, 6)
                Controls(status: status).padding(.top, 10)
            case .finishing:
                FinishingView(status: status).padding(.top, 8)
            case .done:
                DoneView(status: status).padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .foregroundStyle(.white)
        .activityBackgroundTint(Palette.background)
        .activitySystemActionForegroundColor(.white)
    }
}

/// "Opname afronden", how far along (unless the island shows that beside it), the step and a bar;
/// or that it isn't done yet, and to open the app for it.
struct FinishingView: View {
    let status: RecordingStatus
    var showsPercentage = true

    var body: some View {
        let fraction = RecordingText.fraction(status.progress)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                if status.step == .waitsForApp {
                    Text("De opname is nog niet klaar", bundle: .module).font(.headline)
                } else {
                    Text("Opname afronden", bundle: .module).font(.headline)
                }
                Spacer(minLength: 8)
                if let fraction, showsPercentage {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(Palette.secondary)
                }
            }
            StepName(step: status.step)
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .padding(.top, 2)
            if status.step != .waitsForApp {
                ProgressBar(fraction: fraction ?? 0).padding(.top, 8)
            }
        }
    }
}

/// "De opname is klaar" and its length.
struct DoneView: View {
    let status: RecordingStatus
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("De opname is klaar", bundle: .module).font(.headline)
            if let duration = status.duration {
                Text("\(RecordingText.length(duration, locale: locale)). Tik om het verslag te lezen.", bundle: .module)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            } else {
                Text("Tik om het verslag te lezen.", bundle: .module)
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
        }
    }
}

/// Pauze and Stoppen while recording; Verder opnemen and Stoppen while paused.
struct Controls: View {
    let status: RecordingStatus

    var body: some View {
        HStack(spacing: 10) {
            if status.phase == .paused {
                Button(intent: ResumeRecordingIntent()) {
                    ControlLabel(systemImage: "mic.fill", background: .white, foreground: Palette.ink) {
                        Text("Verder opnemen", bundle: .module)
                    }
                }
            } else {
                Button(intent: PauseRecordingIntent()) {
                    ControlLabel(systemImage: "pause.fill", background: Palette.button) {
                        Text("Pauze", bundle: .module)
                    }
                }
            }
            Button(intent: StopRecordingIntent()) {
                ControlLabel(systemImage: "stop.fill", background: Palette.stop) {
                    Text("Stoppen", bundle: .module)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct ControlLabel<Title: View>: View {
    let systemImage: String
    let background: Color
    var foreground: Color = .white
    @ViewBuilder let title: Title

    var body: some View {
        Label { title } icon: { Image(systemName: systemImage) }
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(foreground)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(background, in: .rect(cornerRadius: 14))
    }
}

// MARK: - The Dynamic Island

struct ExpandedTrailing: View {
    let status: RecordingStatus

    var body: some View {
        switch status.phase {
        case .recording, .paused:
            HStack(spacing: 6) {
                Dot(status: status, size: 8)
                RecordingTimer(status: status)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(status.phase == .paused ? Palette.dimmed : .white)
                    .frame(maxWidth: 110, alignment: .trailing)
            }
        case .finishing:
            if let fraction = RecordingText.fraction(status.progress) {
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(Palette.secondary)
            }
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green)
        }
    }
}

struct ExpandedBottom: View {
    let status: RecordingStatus

    var body: some View {
        switch status.phase {
        case .recording, .paused:
            VStack(alignment: .leading, spacing: 6) {
                if status.phase == .paused && status.pausedByCall {
                    Text("Gepauzeerd tijdens een gesprek", bundle: .module)
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
                Controls(status: status)
            }
        case .finishing:
            FinishingView(status: status, showsPercentage: false)
        case .done:
            DoneView(status: status)
        }
    }
}

struct CompactLeading: View {
    let status: RecordingStatus

    var body: some View {
        switch status.phase {
        case .recording, .paused:
            DotAndMic(status: status)
        case .finishing:
            Image(systemName: "waveform").foregroundStyle(.white)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Palette.green)
        }
    }
}

struct CompactTrailing: View {
    let status: RecordingStatus

    var body: some View {
        switch status.phase {
        case .recording, .paused:
            RecordingTimer(status: status)
                .foregroundStyle(status.phase == .paused ? Palette.grey : Palette.red)
                .frame(maxWidth: 64, alignment: .trailing)
        case .finishing:
            FinishingSign(status: status)
        case .done:
            Text("Klaar", bundle: .module).foregroundStyle(Palette.green)
        }
    }
}

struct Minimal: View {
    let status: RecordingStatus

    var body: some View {
        switch status.phase {
        case .recording, .paused:
            DotAndMic(status: status, compact: true)
        case .finishing:
            FinishingSign(status: status)
        case .done:
            Image(systemName: "checkmark").foregroundStyle(Palette.green)
        }
    }
}

// MARK: - Parts

/// "Notulist", with a small icon.
struct AppName: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Palette.icon, in: .rect(cornerRadius: 5))
            Text("Notulist", bundle: .module).foregroundStyle(Palette.header)
        }
    }
}

/// The recorded time: a system timer from the start, standing still while paused, so the activity
/// is not updated every second.
struct RecordingTimer: View {
    let status: RecordingStatus

    var body: some View {
        Text(timerInterval: status.timerStart...Date.distantFuture, pauseTime: status.pausedAt, countsDown: false)
            .monospacedDigit()
            .lineLimit(1)
    }
}

/// "Opname" or "Gepauzeerd".
struct StateName: View {
    let status: RecordingStatus

    var body: some View {
        if status.phase == .paused {
            Text("Gepauzeerd", bundle: .module)
        } else {
            Text("Opname", bundle: .module)
        }
    }
}

struct StepName: View {
    let step: RecordingStatus.Step?

    var body: some View {
        switch step {
        case .lastWords: Text("Laatste woorden uitschrijven…", bundle: .module)
        case .speakers: Text("Sprekers herkennen…", bundle: .module)
        case .waitsForApp: Text("Open Notulist om af te ronden.", bundle: .module)
        case nil: EmptyView()
        }
    }
}

/// Red while recording, grey while paused.
struct Dot: View {
    let status: RecordingStatus
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(status.phase == .paused ? Palette.grey : Palette.red)
            .frame(width: size, height: size)
    }
}

struct DotAndMic: View {
    let status: RecordingStatus
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 2 : 6) {
            Dot(status: status, size: compact ? 6 : 8)
            Image(systemName: status.phase == .paused ? "mic.slash.fill" : "mic.fill")
                .font(compact ? .caption2 : .body)
                .foregroundStyle(status.phase == .paused ? Palette.grey : .white)
        }
    }
}

struct ProgressBar: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(.white.opacity(0.2))
            .frame(height: 5)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(.white).frame(width: proxy.size.width * fraction)
                }
            }
            .frame(height: 5)
    }
}

/// The final pass in the island: a ring, or a sign that it waits for the app.
struct FinishingSign: View {
    let status: RecordingStatus

    var body: some View {
        if status.step == .waitsForApp {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.white)
        } else {
            ProgressRing(fraction: RecordingText.fraction(status.progress))
        }
    }
}

/// How far the final pass is, as a ring; a faint ring while that is not known yet.
struct ProgressRing: View {
    let fraction: Double?

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.25), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: fraction ?? 0)
                .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
    }
}

/// The mockups' colours (docs/design/mockups-ios.html, 2e–2h).
enum Palette {
    static let red = Color(red: 1, green: 0x45 / 255, blue: 0x3a / 255)
    static let stop = Color(red: 0xe2 / 255, green: 0x4b / 255, blue: 0x4a / 255)
    static let grey = Color(red: 0x8e / 255, green: 0x8e / 255, blue: 0x93 / 255)
    static let green = Color(red: 0x30 / 255, green: 0xd1 / 255, blue: 0x58 / 255)
    static let ink = Color(red: 0x1c / 255, green: 0x23 / 255, blue: 0x2c / 255)
    static let icon = LinearGradient(
        colors: [Color(red: 0x4a / 255, green: 0x90 / 255, blue: 0xd9 / 255),
                 Color(red: 0x18 / 255, green: 0x5f / 255, blue: 0xa5 / 255)],
        startPoint: .top, endPoint: .bottom)
    static let button = Color.white.opacity(0.16)
    static let header = Color.white.opacity(0.65)
    static let secondary = Color.white.opacity(0.75)
    static let dimmed = Color.white.opacity(0.7)
    static let background = Color(red: 18 / 255, green: 18 / 255, blue: 18 / 255).opacity(0.74)
}
#endif
