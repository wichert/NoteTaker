import SttKit
import SwiftUI

/// One recording: title, facts, player and transcript (mockup 1).
struct RecordingDetailView: View {
    let model: AppModel
    let recording: Recording
    @State private var player: PlayerModel?
    #if os(macOS)
    @State private var exporting: ExportChoice?
    #endif
    /// The recording's sound, to export or share.
    @State private var audio: RecordingAudio?
    /// The speaker being named, and the name typed so far.
    @State private var naming: UInt32?
    @State private var namingSeen: Transcript?
    @State private var name = ""
    /// The name typed is someone else's: ask whether they are the same person.
    @State private var sameName: (speaker: UInt32, other: UInt32, name: String)?
    @State private var showSuggestions = false
    /// The suggestion whose card was clicked last: its words are highlighted while the cards show.
    @State private var looking: UInt32?
    /// A suggestion's place to show in the transcript.
    @State private var reveal: TranscriptView.Reveal?
    @Environment(\.undoManager) private var undoManager
    #if os(iOS)
    @Environment(\.libraryLayout) private var layout
    /// "Naam wijzigen…" and "Verwijderen…" under "Meer": the library asks.
    @Environment(\.libraryActions) private var actions
    /// An interrupted recording's length, from its audio on disk (it has no duration yet).
    @State private var recordedLength: Double?
    #endif

    private var transcript: Transcript? {
        recording.state == .ready ? model.transcripts[recording.id] : nil
    }

    /// What an exported file is called: a damaged recording has no title.
    private var exportTitle: String {
        recording.title.isEmpty ? String(localized: "Onleesbare opname", bundle: .module) : recording.title
    }

    /// Its sound is on another device, and not here (yet).
    private var lacksSound: Bool { model.missingSound.contains(recording.id) }

    /// What the page loads again for: the recording is finished, or its sound arrived.
    private struct Loaded: Hashable {
        let state: Recording.State
        let lacksSound: Bool
    }

    private var suggestions: [Suggestion] { transcript.map(Suggestions.list) ?? [] }

    /// On iOS the record screen is all there is while it records: over the library (the stack),
    /// or as the whole detail (the iPad), mockups-ios 2a and 7. After Stop the page is back (2c).
    private var showsPage: Bool {
        #if os(iOS)
        model.active.map { $0.id != recording.id || $0.isStopping } ?? true
        #else
        true
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsPage {
                header
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 10)
                #if os(macOS)
                if lacksSound {
                    MissingSoundBar(model: model, recording: recording)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                } else if let player, recording.state != .recording {
                    PlayerBar(player: player)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                }
                #endif
                SameTimeNotes(model: model, recording: recording)
                    .padding(.horizontal, 20)
                Divider()
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(iOS)
                // At the bottom, over the text, which scrolls under it (mockups-ios 3a).
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsPage, lacksSound {
                        MissingSoundBar(model: model, recording: recording)
                    } else if showsPage, let player, recording.state != .recording {
                        PlayerBar(player: player)
                    }
                }
                #endif
        }
        .navigationTitle(showsPage ? recording.title : "")
        #if os(iOS)
        // The title is the page's own heading (mockups-ios 3a); the bar keeps it for the system.
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .toolbar {
            if showsPage {
                // Suggestions are not in version 1 on iOS (ADR 0011).
                if transcript != nil, model.showsSuggestions {
                    ToolbarItem { suggestionsButton }
                }
                ToolbarItem {
                    #if os(iOS)
                    ShareMenu(transcript: transcript, audio: audio, title: exportTitle)
                    #else
                    ExportMenu(hasTranscript: transcript != nil, audio: audio) { exporting = $0 }
                    #endif
                }
                #if os(iOS)
                if let actions {
                    ToolbarItem {
                        Menu {
                            RecordingActions(model: model, recording: recording, actions: actions)
                        } label: {
                            Label { Text("Meer", bundle: .module) } icon: { Image(systemName: "ellipsis.circle") }
                        }
                    }
                }
                #endif
            }
        }
        .inspector(isPresented: Binding(
            get: { showSuggestions && model.showsSuggestions }, set: { showSuggestions = $0 })
        ) {
            SuggestionsView(
                model: model, recording: recording.id, suggestions: suggestions, player: player, looking: looking,
                reveal: { suggestion in
                    looking = suggestion.id
                    reveal = .init(words: suggestion.words)
                }
            )
            .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
        }
        #if os(macOS)
        .fileExporter(
            isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
            document: exporting.flatMap { ExportedDocument($0, transcript: transcript, title: exportTitle) },
            contentType: exporting?.contentType ?? .plainText,
            defaultFilename: exporting?.fileName(exportTitle)
        ) { result in
            exporting = nil
            if case .failure(let error) = result { model.exportFailed(error) }
        }
        #endif
        .task(id: Loaded(state: recording.state, lacksSound: lacksSound)) {
            // A recording made here gets its playback file when it ends; another device's, when it
            // comes in.
            if player == nil && recording.state != .recording && !lacksSound {
                player = PlayerModel(url: model.audioURL(for: recording), duration: recording.duration)
            }
            if recording.state == .ready { _ = await model.transcript(for: recording.id) }
            audio = lacksSound ? nil : await RecordingAudio(recording, at: model.audioURL(for: recording))
        }
        .task(id: recording.id) {
            // Opened: look for its context's words that it hasn't been searched for (ADR 0010).
            if recording.state == .ready && !model.isUpToDate(recording) { model.bringUpToDate(recording.id) }
        }
        #if os(iOS)
        .task(id: model.isInterrupted(recording)) {
            if model.isInterrupted(recording), recording.duration == 0 {
                recordedLength = await model.recordedLength(of: recording.id)
            }
        }
        #endif
        .onChange(of: recording.duration) { _, new in if new > 0 { player?.duration = new } }
        .onDisappear { player?.pause() }
        // What another device changed waits while a speaker is named or chosen (ADR 0012).
        .modifier(EditingSpeakers(model: model, recording: recording.id, asking: naming != nil || sameName != nil))
        .alert(
            Text("Naam geven", bundle: .module),
            isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })
        ) {
            TextField(text: $name) { Text("Naam", bundle: .module) }
                #if os(iOS)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                #endif
            Button { saveName() } label: { Text("Bewaren", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
        } message: {
            Text("De naam komt overal in deze opname te staan.", bundle: .module)
        }
        .confirmationDialog(
            Text("Is dit dezelfde persoon?", bundle: .module),
            isPresented: Binding(get: { sameName != nil }, set: { if !$0 { sameName = nil } }),
            titleVisibility: .questionTitle,
            presenting: sameName
        ) { same in
            Button { merge(same) } label: { Text("Ja, samenvoegen", bundle: .module) }
            Button { keepApart(same) } label: { Text("Nee, apart houden", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
        } message: { same in
            Text("Er is al iemand die \(same.name) heet. Als je ze samenvoegt, komt alles wat ze zeggen bij één persoon.", bundle: .module)
        }
    }

    /// "3 suggesties" opens the cards; with none, "Suggesties zoeken" looks (again).
    @ViewBuilder private var suggestionsButton: some View {
        let count = suggestions.count + model.wordSuggestions(after: recording.id).count
        if model.suggesting == recording.id {
            Button { showSuggestions.toggle() } label: {
                Label { Text("Suggesties zoeken…", bundle: .module) } icon: { ProgressView().controlSize(.small) }
            }
            .help(Text("Suggesties zoeken…", bundle: .module))
        } else if count > 0 {
            Button { showSuggestions.toggle() } label: {
                Label { Text("\(count) suggesties", bundle: .module) } icon: { Image(systemName: "lightbulb") }
                    .labelStyle(.titleAndIcon)
            }
            .help(Text("\(count) suggesties", bundle: .module))
        } else {
            Button {
                model.findSuggestions(recording.id)
                showSuggestions = true
            } label: {
                Label { Text("Suggesties zoeken", bundle: .module) } icon: { Image(systemName: "lightbulb") }
            }
            .help(Text("Suggesties zoeken", bundle: .module))
            .disabled(model.suggestionQueue.contains(recording.id))
        }
    }

    /// `seen`: the text the menu was made from, whose numbers these are.
    private func askName(_ speaker: UInt32, in seen: Transcript) {
        namingSeen = seen
        name = seen.speakers.first { $0.id == speaker }?.name ?? ""
        naming = speaker
    }

    private func saveName() {
        guard let speaker = naming else { return }
        let typed = name, seen = namingSeen
        model.beginEditing(recording.id)
        Task {
            defer { model.endEditing(recording.id) }
            if let other = await model.renameSpeaker(recording.id, speaker: speaker, to: typed, seen: seen, undo: undoManager) {
                // Quote the name as the other speaker has it ("Anna", not "anna").
                let existing = (seen ?? model.transcripts[recording.id])?.speakers.first { $0.id == other }?.name
                sameName = (speaker, other, existing ?? typed.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    private func merge(_ same: (speaker: UInt32, other: UInt32, name: String)) {
        model.beginEditing(recording.id)
        Task {
            defer { model.endEditing(recording.id) }
            await model.mergeSpeakers(recording.id, from: same.speaker, into: same.other, seen: namingSeen, undo: undoManager)
        }
    }

    private func keepApart(_ same: (speaker: UInt32, other: UInt32, name: String)) {
        model.beginEditing(recording.id)
        Task {
            defer { model.endEditing(recording.id) }
            await model.renameSpeaker(recording.id, speaker: same.speaker, to: same.name, force: true, seen: namingSeen, undo: undoManager)
        }
    }

    private var speakerActions: SpeakerActions? {
        guard let transcript else { return nil }
        let model = model, id = recording.id, undo = undoManager
        var actions = SpeakerActions(
            transcript: transcript,
            rename: { askName($0, in: transcript) },
            move: { paragraph, speaker in
                Task { await model.setSpeaker(id, of: paragraph, to: speaker, seen: transcript, undo: undo) }
            },
            give: { first, count, speaker in
                Task { await model.giveWords(id, first: first, count: count, to: speaker, seen: transcript, undo: undo) }
            })
        // "Spreker kiezen" for selected words goes with fixing them (ADR 0011).
        if !model.showsSuggestions { actions.give = nil }
        return actions
    }

    /// The title, which is changed by typing in it, and the facts.
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if recording.isDamaged == true {
                Text("Onleesbare opname", bundle: .module).font(.title2.weight(.semibold))
            } else {
                #if os(iOS)
                // Renamed under "Meer" (mockups-ios 3a).
                Text(verbatim: recording.title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                #else
                CommitField(
                    value: recording.title, prompt: Text("Naam van de opname", bundle: .module),
                    font: .title2.weight(.semibold)
                ) { model.rename(recording.id, to: $0, undo: undoManager) }
                .help(Text("Klik om de naam te wijzigen", bundle: .module))
                #endif
            }
            #if os(iOS)
            chips
            #else
            // While it is recorded, the recording screen's row has the context and "Woorden…"
            // (mockup 8); the chip and the button are for afterwards (mockup 11).
            let words = recording.isDamaged != true && model.active?.id != recording.id
            HStack(spacing: 6) {
                if words {
                    // The context chip opens "Woorden en stukken" (mockup 11).
                    Button { model.prepare = .words(recording.id) } label: {
                        Chip(model.context(of: recording).name, systemImage: "folder")
                    }
                    .buttonStyle(.plain)
                    .help(Text("Woorden en stukken", bundle: .module))
                }
                Chip(Formatting.dayAndTime(recording.createdAt))
                if recording.duration > 0 { Chip(Formatting.length(recording.duration)) }
                if let transcript, recording.state == .ready {
                    Chip(String(localized: "\(Int(transcriptWordCount(transcript: transcript))) woorden", bundle: .module))
                    if transcript.speakers.count > 1 {
                        Chip(String(localized: "\(transcript.speakers.count) sprekers", bundle: .module))
                    }
                }
                if words {
                    Button { model.prepare = .words(recording.id) } label: {
                        Label { Text("Woorden…", bundle: .module) } icon: { Image(systemName: "book") }
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .padding(.leading, 4)
                }
                Spacer()
            }
            // A row of their own: with the others they don't fit a narrow window.
            if model.offersSync, recording.device != nil || recording.sync != nil {
                HStack(spacing: 6) {
                    syncChips
                    Spacer()
                }
            }
            #endif
        }
    }

    #if os(iOS)
    /// The context, when, how long and how many speak (mockups-ios 3a), on more lines when they
    /// don't fit. No words are added after a recording on iOS (ADR 0011): the context is named
    /// only, also while it is finished (2c, 2d).
    private var chips: some View {
        FlowRow(spacing: 6) {
            if recording.isDamaged != true {
                Chip(model.context(of: recording).name, systemImage: "folder").lineLimit(1)
            }
            Chip(Formatting.dayAndTime(recording.createdAt))
            if length > 0 { Chip(Formatting.length(length)) }
            if let transcript, recording.state == .ready, transcript.speakers.count > 1 {
                Chip(String(localized: "\(transcript.speakers.count) sprekers", bundle: .module))
            }
            syncChips
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    #endif

    /// The device it was made on; that it syncs otherwise than its context (mockups-sync 4); that
    /// it isn't in iCloud yet.
    @ViewBuilder private var syncChips: some View {
        if model.offersSync, recording.isDamaged != true {
            if let device = recording.device {
                // Only an import has the name of a file it came from.
                Chip(recording.originalFileName.isEmpty
                    ? String(localized: "Opgenomen met \(device.name)", bundle: .module)
                    : String(localized: "Geïmporteerd op \(device.name)", bundle: .module))
                    .lineLimit(1)
            }
            if model.syncs(recording) != (model.context(of: recording).sync == true) {
                if model.syncs(recording) {
                    Chip(String(localized: "Synchroniseert via iCloud", bundle: .module), systemImage: "icloud").lineLimit(1)
                } else {
                    Chip(String(localized: "Alleen op deze Mac", bundle: .module), systemImage: "lock").lineLimit(1)
                }
            }
            if model.inCloud(recording), recording.state == .ready, model.syncOutline.unsent.contains(recording.id) {
                Chip(String(localized: "Nog niet gesynchroniseerd", bundle: .module), systemImage: "icloud.and.arrow.up").lineLimit(1)
            }
        }
    }

    #if os(iOS)
    /// How long it is: while it is finished, what was recorded; interrupted, what is on disk.
    private var length: Double {
        if let active = model.active, active.id == recording.id { return active.status.duration }
        return recording.duration > 0 ? recording.duration : recordedLength ?? 0
    }

    /// After Stop (mockups-ios 2c): what is being done and how far, and the text so far.
    private func finishing(_ active: ActiveRecording) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            FinishingBanner(active: active)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            TextSoFar(segments: active.segments).equatable()
        }
    }

    /// Interrupted (mockups-ios 2d): go on recording, or finish it.
    private var interrupted: some View {
        VStack(spacing: 10) {
            Image(systemName: "pause.circle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("Deze opname is onderbroken", bundle: .module)
                .font(.title3.weight(.semibold))
            Text("Notulist werd gesloten tijdens het opnemen. Wat al is opgenomen, is bewaard.", bundle: .module)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            VStack(spacing: 10) {
                Button { Task { await model.continueRecording(recording.id) } } label: {
                    Label { Text("Doorgaan met opnemen", bundle: .module) } icon: { Image(systemName: "mic.fill") }
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canRecord)
                Button { model.finishInterrupted(recording.id) } label: {
                    Text("Afronden", bundle: .module).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .frame(maxWidth: 360)
            .padding(.top, 14)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    #endif

    @ViewBuilder private var content: some View {
        switch recording.state {
        case .ready:
            if let transcript {
                if transcript.segments.isEmpty {
                    ContentUnavailableView {
                        Label { Text("Geen spraak gevonden", bundle: .module) } icon: { Image(systemName: "waveform.slash") }
                    } description: {
                        Text("In deze opname is niemand te horen.", bundle: .module)
                    }
                } else {
                    // Fixing and suggestions are not in version 1 on iOS (ADR 0011).
                    let suggesting = model.showsSuggestions
                    TranscriptView(
                        paragraphs: transcriptParagraphs(transcript: transcript), player: player,
                        speakers: speakerActions,
                        fix: suggesting
                            ? FixActions(model: model, recording: recording.id, player: player, undo: undoManager) : nil,
                        suggested: suggesting ? Set(suggestions.flatMap(\.words)) : [],
                        // Until it is taken over or ignored, or the cards are closed.
                        looking: suggesting && showSuggestions ? suggestions.first { $0.id == looking }?.words : nil,
                        reveal: reveal)
                }
            } else if model.unreadableTranscripts.contains(recording.id) {
                ContentUnavailableView {
                    Label { Text("Het verslag kan niet worden gelezen", bundle: .module) } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                } description: {
                    Text("Het bestand is beschadigd of komt van een nieuwere versie van Notulist. De opname zelf is bewaard.", bundle: .module)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .importing:
            VStack(alignment: .leading, spacing: 0) {
                ImportStatus(progress: model.importProgress[recording.id], queued: model.queue.first != recording.id)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                let segments = model.liveSegments[recording.id] ?? []
                TranscriptView(
                    paragraphs: transcriptParagraphs(transcript: Transcript(
                        schemaVersion: 2, duration: recording.duration, segments: segments, speakers: [])),
                    player: player)
            }
        case .recording:
            if let active = model.active, active.id == recording.id {
                #if os(iOS)
                if active.isStopping {
                    finishing(active)
                } else if layout == .split {
                    RecordingView(model: model, active: active)
                } else {
                    // Behind the record screen, which lies over the library.
                    Color.clear
                }
                #else
                RecordingView(model: model, active: active)
                #endif
            } else if model.queue.contains(recording.id) {
                VStack(alignment: .leading, spacing: 0) {
                    ImportStatus(progress: model.importProgress[recording.id], queued: model.queue.first != recording.id)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                    TranscriptView(
                        paragraphs: transcriptParagraphs(transcript: Transcript(
                            schemaVersion: 2, duration: 0, segments: model.liveSegments[recording.id] ?? [],
                            speakers: [])),
                        player: nil, speakers: SpeakerActions(transcript: Transcript(
                            schemaVersion: 2, duration: 0, segments: [], speakers: [])))
                }
            } else {
                #if os(iOS)
                interrupted
                #else
                ContentUnavailableView {
                    Label { Text("Deze opname is onderbroken", bundle: .module) } icon: { Image(systemName: "pause.circle") }
                } description: {
                    Text("Notulist werd gesloten tijdens het opnemen. Wat al is opgenomen, is bewaard.", bundle: .module)
                } actions: {
                    Button { Task { await model.continueRecording(recording.id) } } label: {
                        Text("Doorgaan met opnemen", bundle: .module)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canRecord)
                    Button { model.finishInterrupted(recording.id) } label: { Text("Afronden", bundle: .module) }
                }
                #endif
            }
        case .failed where recording.isDamaged == true:
            ContentUnavailableView {
                Label { Text("Deze opname kan niet worden gelezen", bundle: .module) } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            } description: {
                Text("Een bestand van deze opname is beschadigd. Als je de opname verwijdert, gaat die naar de prullenmand.", bundle: .module)
            }
        case .failed:
            ContentUnavailableView {
                Label { Text("Uitschrijven niet gelukt", bundle: .module) } icon: { Image(systemName: "exclamationmark.triangle") }
            } description: {
                // The import's own error stays in recording.json; it is not for the user.
                Text("Notulist kan dit bestand niet uitschrijven. Misschien is het beschadigd, of zit er geen geluid in.", bundle: .module)
            } actions: {
                Button { Task { await model.retry(recording.id) } } label: { Text("Opnieuw proberen", bundle: .module) }
            }
        }
    }
}

private struct Chip: View {
    let text: String
    let systemImage: String?
    init(_ text: String, systemImage: String? = nil) {
        self.text = text
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(verbatim: text)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }
}

#if os(iOS)
/// The text under the final pass's progress. Made again only when the text changes, not for every
/// progress: the paragraphs of a long recording take tens of milliseconds.
private struct TextSoFar: View, Equatable {
    let segments: [UInt64: Segment]

    var body: some View {
        TranscriptView(
            paragraphs: transcriptParagraphs(transcript: Transcript(
                schemaVersion: 2, duration: 0, segments: segments.values.sorted { $0.start < $1.start }, speakers: [])),
            player: nil, speakers: SpeakerActions(transcript: Transcript(
                schemaVersion: 2, duration: 0, segments: [], speakers: [])))
    }
}

/// After Stop (mockups-ios 2c): the step and how far it is, as the Lock Screen shows it, and
/// whether the person may leave.
private struct FinishingBanner: View {
    let active: ActiveRecording

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(active.speakerProgress == nil ? "Laatste woorden uitschrijven…" : "Sprekers herkennen…", bundle: .module)
                Spacer(minLength: 8)
                if let progress = active.finishingProgress {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .font(.subheadline)
            ProgressView(value: active.finishingProgress ?? 0)
            Group {
                if active.finishingSupport == .granted {
                    Text("Je kunt Notulist gerust verlaten; het afronden gaat door.", bundle: .module)
                } else {
                    // Its place is kept while the system hasn't answered yet.
                    Text("Laat Notulist open tot de opname klaar is.", bundle: .module)
                        .opacity(active.finishingSupport == .asked ? 0 : 1)
                        .accessibilityHidden(active.finishingSupport == .asked)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}
#endif

private struct ImportStatus: View {
    let progress: Double?
    let queued: Bool

    var body: some View {
        HStack(spacing: 10) {
            if let progress {
                ProgressView(value: progress).frame(maxWidth: 240)
                Text("Wordt uitgeschreven · \(Int((progress * 100).rounded()))%", bundle: .module)
            } else {
                ProgressView().controlSize(.small)
                Text(queued ? "In de wachtrij" : "Spraakherkenning wordt voorbereid…", bundle: .module)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }
}

/// Views side by side, on as many lines as they need (the header's chips on a phone).
struct FlowRow: Layout {
    var spacing: CGFloat

    /// Where each of views this size goes in this width: left to right, a new line when the next
    /// one doesn't fit (one that is wider than the line gets a line of its own).
    static func places(of sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> [CGPoint] {
        var places: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for size in sizes {
            if x > 0 && x + size.width > width {
                x = 0
                y += line + spacing
                line = 0
            }
            places.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            line = max(line, size.height)
        }
        return places
    }

    private func sizes(_ subviews: Subviews, width: CGFloat) -> [CGSize] {
        subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let sizes = sizes(subviews, width: width)
        let places = Self.places(of: sizes, width: width, spacing: spacing)
        let right = zip(places, sizes).map { $0.x + $1.width }.max() ?? 0
        let bottom = zip(places, sizes).map { $0.y + $1.height }.max() ?? 0
        return CGSize(width: proposal.width ?? right, height: bottom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = sizes(subviews, width: bounds.width)
        let places = Self.places(of: sizes, width: bounds.width, spacing: spacing)
        for (view, (place, size)) in zip(subviews, zip(places, sizes)) {
            view.place(
                at: CGPoint(x: bounds.minX + place.x, y: bounds.minY + place.y), proposal: ProposedViewSize(size))
        }
    }
}

struct PlayerBar: View {
    let player: PlayerModel
    @State private var scrubbing: Double?

    var body: some View {
        #if os(iOS)
        bar
        #else
        HStack(spacing: 10) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.space, modifiers: [])
            .help(player.isPlaying ? Text("Pauze", bundle: .module) : Text("Afspelen", bundle: .module))
            Text(verbatim: Formatting.clock(scrubbing ?? player.time)).monospacedDigit()
            Slider(
                value: Binding(get: { scrubbing ?? player.time }, set: { scrubbing = $0 }),
                in: 0...max(player.duration, 0.1)
            ) { editing in
                if !editing, let t = scrubbing {
                    player.seek(to: t)
                    scrubbing = nil
                }
            }
            .controlSize(.small)
            Text(verbatim: Formatting.clock(player.duration)).monospacedDigit()
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        #endif
    }

    #if os(iOS)
    /// At the bottom of the page, the whole width (mockups-ios 3a): a round button to tap.
    private var bar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button { player.toggle() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.tint, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])
                .accessibilityLabel(player.isPlaying ? Text("Pauze", bundle: .module) : Text("Afspelen", bundle: .module))
                Text(verbatim: Formatting.clock(scrubbing ?? player.time)).monospacedDigit()
                Slider(
                    value: Binding(get: { scrubbing ?? player.time }, set: { scrubbing = $0 }),
                    in: 0...max(player.duration, 0.1)
                ) { editing in
                    if !editing, let t = scrubbing {
                        player.seek(to: t)
                        scrubbing = nil
                    }
                }
                Text(verbatim: Formatting.clock(player.duration)).monospacedDigit()
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.leading, 11)
            .padding(.trailing, 16)
            .padding(.vertical, 5)
        }
        .background(.bar)
    }
    #endif
}
