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
            if active.isMeeting { meetingNote }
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

    /// For a meeting: a tip, or a hint when nothing is heard from the Mac.
    @ViewBuilder private var meetingNote: some View {
        Divider()
        if active.hearsNothingFromTheMac {
            HStack(spacing: 10) {
                Image(systemName: "speaker.slash").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("De anderen in de vergadering zijn nog niet te horen", bundle: .module)
                        .font(.callout.weight(.semibold))
                    Text("Zet Notulist aan bij Privacy en beveiliging › Scherm- en systeemaudio-opname. Je eigen stem wordt wel opgenomen.", bundle: .module)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { openSoundSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        } else {
            Label { Text("Met een koptelefoon wordt de tekst beter.", bundle: .module) } icon: {
                Image(systemName: "headphones")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }

    private func openSoundSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        #endif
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
                if let p = active.speakerProgress {
                    ProgressView(value: p).frame(width: 80)
                    Text("Sprekers herkennen…", bundle: .module).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Wordt afgerond…", bundle: .module).foregroundStyle(.secondary)
                }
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

/// The text so far, following the newest words, by speaker as they become known.
private struct LiveTranscript: View {
    let segments: [Segment]

    /// A run of text by one speaker (or not yet known), as in the finished transcript.
    struct Block: Identifiable {
        let id: String
        var speaker: UInt32?
        var start: Double
        var end: Double
        var parts: [(text: String, final: Bool)]
    }

    /// Sentences grouped at a change of speaker or a pause of 2 seconds or more. Text without a
    /// speaker yet (still being spoken) joins the block before it.
    private var blocks: [Block] {
        var out: [Block] = []
        for segment in segments {
            let final = segment.status == .final
            for (i, sentence) in segment.sentences.enumerated() where !sentence.text.isEmpty {
                if var last = out.last,
                    sentence.start - last.end < 2,
                    sentence.speaker == nil || sentence.speaker == last.speaker || last.speaker == nil
                {
                    last.speaker = last.speaker ?? sentence.speaker
                    last.end = max(last.end, sentence.end)
                    last.parts.append((sentence.text, final))
                    out[out.count - 1] = last
                } else {
                    out.append(Block(
                        id: "\(segment.id)-\(i)", speaker: sentence.speaker, start: sentence.start,
                        end: sentence.end, parts: [(sentence.text, final)]))
                }
            }
        }
        return out
    }

    var body: some View {
        if segments.allSatisfy({ $0.sentences.isEmpty }) {
            ContentUnavailableView {
                Label { Text("Begin maar met praten", bundle: .module) } icon: { Image(systemName: "waveform") }
            } description: {
                Text("De tekst verschijnt hier terwijl er gesproken wordt.", bundle: .module)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(blocks) { block in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                if let speaker = block.speaker {
                                    Text(verbatim: AppModel.speakerFallback.replacingOccurrences(of: "{}", with: "\(speaker)"))
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(verbatim: Formatting.clock(block.start))
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                            Text(text(block))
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

    private func text(_ block: Block) -> AttributedString {
        var out = AttributedString()
        for part in block.parts {
            var piece = AttributedString((out.characters.isEmpty ? "" : " ") + part.text)
            if !part.final { piece.foregroundColor = .secondary }
            out += piece
        }
        return out
    }
}
