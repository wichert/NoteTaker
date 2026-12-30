import SttKit
import SwiftUI

/// A recording in progress (mockups 2 and 8): time, level, Pause and Stop; the context and the
/// words in use; and the text as it is spoken. Text that can still change is grey; it turns black
/// once it is final. Documents dropped here give their words from now on.
/// On iOS the iPhone's record screen (mockups-ios 2a, 2b): the context at the top, the time and
/// the level, the text, and the big Pauze and Stoppen always in the same place; no words are
/// added during the recording there (ADR 0011).
struct RecordingView: View {
    let model: AppModel
    let active: ActiveRecording
    @State private var levels: [Float] = Array(repeating: 0, count: Self.bars)
    @State private var dropTargeted = false
    @Environment(\.undoManager) private var undo
    #if os(iOS)
    @Environment(\.libraryLayout) private var layout
    @ScaledMetric(relativeTo: .largeTitle) private var timeSize: CGFloat = 46
    #endif

    /// The level meter's bars.
    #if os(iOS)
    static let bars = 24
    #else
    static let bars = 48
    #endif

    var body: some View {
        #if os(iOS)
        screen
        #else
        VStack(spacing: 0) {
            controls
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            if !active.isStopping, let pause = active.pause, pause.byTheSystem { interruptionNote(pause) }
            if !active.isStopping, let other = active.alsoRecording { AlsoRecordingNote(device: other) }
            Divider()
            wordsRow
            if active.isMeeting { meetingNote }
            Divider()
            if let note = active.documentNote { documentNote(note) }
            LiveTranscript(segments: active.orderedSegments)
            Divider()
            PrivacyLabel(inCloud: model.recording(active.id).map(model.inCloud) == true)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
        .onChange(of: active.status) { _, status in
            levels.removeFirst()
            levels.append(active.isPaused ? 0 : status.level)
        }
        .animation(.default, value: active.documentNote)
        // Before the library's own: a document gives words to this recording; sound is imported.
        .dropDestination(for: URL.self) { urls, _ in
            LibraryView.drop(urls, on: model, documents: .recording(active.id))
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        #endif
    }

    #if os(macOS)
    /// The context (it can be changed: a change during the recording), the words in use, and
    /// where more come from (mockup 8).
    @ViewBuilder private var wordsRow: some View {
        if let recording = model.recording(active.id) {
            let context = model.context(of: recording)
            HStack(spacing: 10) {
                Menu {
                    Picker(selection: Binding(
                        get: { context.id },
                        set: { model.moveRecording(active.id, to: $0, undo: undo) }
                    )) {
                        ForEach(model.sidebarContexts) { c in ContextChoice(model: model, context: c).tag(c.id) }
                    } label: {
                        Text("Context", bundle: .module)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Label { Text(verbatim: context.name) } icon: { Image(systemName: "folder") }
                }
                .fixedSize()
                Text("\(recording.words?.count ?? 0) woorden van deze opname · \(context.terms.count) van \(context.name)", bundle: .module)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button { model.addDocumentsRequest = .recording(active.id) } label: {
                    Label { Text("Stukken toevoegen…", bundle: .module) } icon: { Image(systemName: "doc.badge.plus") }
                }
                Button { model.prepare = .words(active.id) } label: {
                    Label { Text("Woorden…", bundle: .module) } icon: { Image(systemName: "book") }
                }
            }
            .font(.callout)
            .controlSize(.small)
            .disabled(active.isStopping)
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }
    #endif

    /// "12 woorden uit voortgang.pptx worden vanaf nu gebruikt…", or that it could not be read.
    private func documentNote(_ note: ActiveRecording.DocumentNote) -> some View {
        HStack(spacing: 8) {
            if note.failed {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Kon \(note.name) niet lezen", bundle: .module)
            } else {
                Image(systemName: "checkmark")
                if model.showsSuggestions {
                    Text("\(note.count) woorden uit \(note.name) worden vanaf nu gebruikt. Wat al gezegd is, wordt na afloop nagekeken.", bundle: .module)
                } else {
                    // Without suggestions (iOS, ADR 0011) what was said before isn't looked at again.
                    Text("\(note.count) woorden uit \(note.name) worden vanaf nu gebruikt.", bundle: .module)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .transition(.opacity)
    }

    #if os(macOS)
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
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    #endif

    /// Paused by the system (mockup 2b): a call, or another app that took the microphone.
    private func interruptionNote(_ pause: ActiveRecording.Pause) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: pause == .call ? "phone.fill" : "mic.slash.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                if pause == .call {
                    Text("Gepauzeerd tijdens een gesprek", bundle: .module).fontWeight(.medium)
                    Text("Wat al is opgenomen, is bewaard. Neem verder op als het gesprek voorbij is.", bundle: .module)
                        .foregroundStyle(.secondary)
                } else if pause == .unavailable {
                    Text("Gepauzeerd: de microfoon is even niet beschikbaar", bundle: .module).fontWeight(.medium)
                    Text("Wat al is opgenomen, is bewaard.", bundle: .module)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Gepauzeerd: een andere app had de microfoon nodig", bundle: .module).fontWeight(.medium)
                    Text("Wat al is opgenomen, is bewaard.", bundle: .module)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    #if os(iOS)
    /// The iPhone's record screen (2a, 2b), also the iPad's detail while recording (7). A banner
    /// never moves the buttons: the text takes what height is left.
    private var screen: some View {
        VStack(spacing: 0) {
            contextMenu
                .padding(.top, 10)
            status
                .padding(.top, 22)
                .padding(.bottom, 14)
            if !active.isStopping, let pause = active.pause, pause.byTheSystem { interruptionNote(pause) }
            if !active.isStopping, let other = active.alsoRecording { AlsoRecordingNote(device: other) }
            if let note = active.documentNote { documentNote(note) }
            LiveTranscript(segments: active.orderedSegments, fadesAtTheTop: true)
            PrivacyLabel(inCloud: model.recording(active.id).map(model.inCloud) == true)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 10)
            buttons
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: active.status) { _, status in
            levels.removeFirst()
            levels.append(active.isPaused ? 0 : status.level)
        }
        .animation(.default, value: active.pause)
        .animation(.default, value: active.alsoRecording)
        .animation(.default, value: active.documentNote)
        // No words are added during a recording on iOS (ADR 0011): sound files are imported.
        .dropDestination(for: URL.self) { urls, _ in
            LibraryView.drop(urls, on: model, documents: nil)
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.tint, lineWidth: 3)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The context, in a capsule at the top: a tap changes it (a change during the recording).
    @ViewBuilder private var contextMenu: some View {
        if let recording = model.recording(active.id) {
            let context = model.context(of: recording)
            Menu {
                Picker(selection: Binding(
                    get: { context.id },
                    set: { model.moveRecording(active.id, to: $0, undo: undo) }
                )) {
                    ForEach(model.sidebarContexts) { c in ContextChoice(model: model, context: c).tag(c.id) }
                } label: {
                    Text("Context", bundle: .module)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                    Text(verbatim: context.name).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.fill.tertiary, in: Capsule())
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .disabled(active.isStopping)
            .accessibilityLabel(Text("Context", bundle: .module))
            .accessibilityValue(Text(verbatim: context.name))
            .padding(.horizontal, 20)
        }
    }

    /// "Opname" or "Gepauzeerd", the time and the level; while it starts, that it is getting ready.
    private var status: some View {
        let paused = active.isPaused
        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(paused ? Color.secondary : Color.red)
                    .frame(width: 9, height: 9)
                if paused {
                    Text("Gepauzeerd", bundle: .module).foregroundStyle(.secondary)
                } else {
                    Text("Opname", bundle: .module).foregroundStyle(.red)
                }
            }
            .font(.footnote.weight(.medium))
            Text(verbatim: Formatting.clock(active.status.duration))
                .font(.system(size: timeSize, weight: .light).monospacedDigit())
                .foregroundStyle(paused ? .secondary : .primary)
                .contentTransition(.numericText())
            Group {
                if active.isStarting {
                    Text("Spraakherkenning wordt voorbereid…", bundle: .module)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    LevelMeter(levels: levels)
                        .frame(width: 160)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 30)
        }
        .accessibilityElement(children: .combine)
    }

    /// Pauze (or Verder opnemen) and Stoppen, big and always in the same place: Stoppen in the
    /// middle, with an empty column on its right.
    private var buttons: some View {
        HStack(alignment: .bottom, spacing: 18) {
            Group {
                if active.isPaused {
                    Button { model.resumeRecording() } label: {
                        RecordControl {
                            Circle().fill(.red)
                            Image(systemName: "mic.fill").font(.system(size: 24)).foregroundStyle(.white)
                        } label: {
                            Text("Doorgaan", bundle: .module).foregroundStyle(.primary).fontWeight(.medium)
                        }
                    }
                } else {
                    Button { model.pauseRecording() } label: {
                        RecordControl {
                            Circle().fill(.fill.secondary)
                            Image(systemName: "pause.fill").font(.system(size: 24)).foregroundStyle(.primary)
                        } label: {
                            Text("Pauze", bundle: .module)
                        }
                    }
                }
            }
            // Not before the microphone has started: it would record while shown paused.
            .disabled(active.isStarting || active.isStopping)
            .frame(width: 96)
            Button { Task { await model.stopRecording() } } label: {
                RecordControl(size: 76) {
                    Circle().strokeBorder(Color(uiColor: .systemGray3), lineWidth: 3)
                    RoundedRectangle(cornerRadius: 7).fill(.red).frame(width: 30, height: 30)
                } label: {
                    Text("Stoppen", bundle: .module)
                }
            }
            .modifier(StopKey(enabled: layout == .stack))
            .disabled(active.isStopping)
            .frame(width: 96)
            Color.clear.frame(width: 96, height: 1)
        }
        .buttonStyle(RecordControlStyle())
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .overlay(alignment: .top) { Divider() }
    }
    #endif

    #if os(macOS)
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
            }
        }
        .controlSize(.large)
    }
    #endif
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
    /// The text fades out under the top edge (mockups-ios 2a).
    var fadesAtTheTop = false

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
                                #if os(macOS)
                                // Not on iOS: a long press during a meeting would select.
                                .textSelection(.enabled)
                                #endif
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
            #if os(iOS)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: fadesAtTheTop ? 40 : 0)
                    Color.black
                }
            }
            #endif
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

#if os(iOS)
/// One of the record screen's big buttons: a round face over its label.
private struct RecordControl<Face: View, Caption: View>: View {
    var size: CGFloat = 56
    @ViewBuilder let face: Face
    @ViewBuilder let label: Caption

    var body: some View {
        VStack(spacing: 6) {
            ZStack { face }
                .frame(width: size, height: size)
                .accessibilityHidden(true)
            label
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// Dimmed while pressed, faint while it can't be used.
private struct RecordControlStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.5 : 1) : 0.35)
    }
}

/// ⌘. stops, on an iPad's keyboard. Only on the record screen over the library: under it the
/// library's own key can't be reached; beside it (the iPad's detail) that key works.
private struct StopKey: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.keyboardShortcut(".", modifiers: .command)
        } else {
            content
        }
    }
}
#endif
