import SttKit
import SwiftUI

/// A recording in progress (mockup 2): time, level, Pause and Stop, and the text as it is spoken.
/// Text that can still change is grey; it turns black once it is final.
struct RecordingView: View {
    let model: AppModel
    let active: ActiveRecording
    @State private var levels: [Float] = Array(repeating: 0, count: 48)

    var body: some View {
        VStack(spacing: 0) {
            controls
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            Divider()
            LiveTranscript(segments: active.orderedSegments)
            Divider()
            Label { Text("Alles blijft op deze Mac", bundle: .module) } icon: { Image(systemName: "lock.fill") }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
        .onChange(of: active.status) { _, status in
            levels.removeFirst()
            levels.append(active.isPaused ? 0 : status.level)
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Circle()
                .fill(active.isPaused ? Color.secondary : Color.red)
                .frame(width: 10, height: 10)
            Text(verbatim: Formatting.clock(active.status.duration))
                .font(.title2.monospacedDigit())
            LevelMeter(levels: levels)
                .frame(height: 28)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            if active.isStopping {
                ProgressView().controlSize(.small)
                Text("Wordt afgerond…", bundle: .module).foregroundStyle(.secondary)
            } else {
                if active.isPaused {
                    Button { model.resumeRecording() } label: {
                        Label { Text("Doorgaan", bundle: .module) } icon: { Image(systemName: "record.circle") }
                    }
                } else {
                    Button { model.pauseRecording() } label: {
                        Label { Text("Pauze", bundle: .module) } icon: { Image(systemName: "pause.fill") }
                    }
                }
                Button { Task { await model.stopRecording() } } label: {
                    Label { Text("Stoppen", bundle: .module) } icon: { Image(systemName: "stop.fill") }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(".", modifiers: .command)
            }
        }
        .controlSize(.large)
    }
}

/// Recent loudness as bars, newest on the right.
private struct LevelMeter: View {
    let levels: [Float]

    var body: some View {
        GeometryReader { geo in
            let gap: CGFloat = 2
            let width = max((geo.size.width - gap * CGFloat(levels.count - 1)) / CGFloat(levels.count), 1)
            HStack(alignment: .center, spacing: gap) {
                ForEach(levels.indices, id: \.self) { i in
                    Capsule()
                        .fill(.tint.opacity(0.75))
                        .frame(width: width, height: max(2, geo.size.height * CGFloat(levels[i])))
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}

/// The text so far, following the newest words.
private struct LiveTranscript: View {
    let segments: [Segment]

    /// Segments grouped into paragraphs at pauses of 2 seconds or more, as in the finished
    /// transcript.
    private var paragraphs: [[Segment]] {
        var out: [[Segment]] = []
        for segment in segments {
            if let last = out.last?.last, segment.start - last.end < 2 {
                out[out.count - 1].append(segment)
            } else {
                out.append([segment])
            }
        }
        return out
    }

    var body: some View {
        if segments.isEmpty {
            ContentUnavailableView {
                Label { Text("Begin maar met praten", bundle: .module) } icon: { Image(systemName: "waveform") }
            } description: {
                Text("De tekst verschijnt hier terwijl er gesproken wordt.", bundle: .module)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(paragraphs, id: \.first!.id) { paragraph in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: Formatting.clock(paragraph.first!.start))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                            Text(text(paragraph))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(20)
            }
            // Short text starts at the top; once it fills the view, the view follows the newest words.
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
        }
    }

    private func text(_ paragraph: [Segment]) -> AttributedString {
        var out = AttributedString()
        for segment in paragraph {
            let words = segment.sentences.map(\.text).joined(separator: " ")
            guard !words.isEmpty else { continue }
            var part = AttributedString((out.characters.isEmpty ? "" : " ") + words)
            if segment.status != .final { part.foregroundColor = .secondary }
            out += part
        }
        return out
    }
}
