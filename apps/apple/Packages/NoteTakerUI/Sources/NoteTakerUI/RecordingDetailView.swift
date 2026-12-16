import SttKit
import SwiftUI

/// One recording: title, facts, player and transcript (mockup 1).
struct RecordingDetailView: View {
    let model: AppModel
    let recording: Recording
    @State private var player: PlayerModel?
    @State private var exporting: ExportFormat?
    /// The speaker being named, and the name typed so far.
    @State private var naming: UInt32?
    @State private var name = ""
    /// The name typed is someone else's: ask whether they are the same person.
    @State private var sameName: (speaker: UInt32, other: UInt32, name: String)?
    @State private var showSuggestions = false
    /// The suggestion whose card was clicked last: its words are highlighted while the cards show.
    @State private var looking: UInt32?
    /// A suggestion's place to show in the transcript.
    @State private var reveal: TranscriptView.Reveal?
    @Environment(\.undoManager) private var undoManager

    private var transcript: Transcript? {
        recording.state == .ready ? model.transcripts[recording.id] : nil
    }

    private var suggestions: [Suggestion] { transcript.map(Suggestions.list) ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 10)
            if let player, recording.state != .recording {
                PlayerBar(player: player)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
            }
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(recording.title)
        .toolbar {
            if transcript != nil {
                ToolbarItem { suggestionsButton }
            }
            ToolbarItem {
                ExportMenu(enabled: transcript != nil) { exporting = $0 }
            }
        }
        .inspector(isPresented: $showSuggestions) {
            SuggestionsView(
                model: model, recording: recording.id, suggestions: suggestions, player: player, looking: looking,
                reveal: { suggestion in
                    looking = suggestion.id
                    reveal = .init(words: suggestion.words)
                }
            )
            .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
        }
        .fileExporter(
            isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
            document: exporting.flatMap { format in transcript.map { ExportedText(transcript: $0, format: format, title: recording.title) } },
            contentType: exporting.map(ExportedText.contentType) ?? .plainText,
            defaultFilename: recording.title
        ) { _ in exporting = nil }
        .task(id: recording.state) {
            // A recording made here gets its playback file when it ends.
            if player == nil && recording.state != .recording {
                player = PlayerModel(url: model.audioURL(for: recording), duration: recording.duration)
            }
            if recording.state == .ready { _ = await model.transcript(for: recording.id) }
        }
        .task(id: recording.id) {
            // Opened: look for its context's words that it hasn't been searched for (ADR 0010).
            if recording.state == .ready && !model.isUpToDate(recording) { model.bringUpToDate(recording.id) }
        }
        .onChange(of: recording.duration) { _, new in if new > 0 { player?.duration = new } }
        .onDisappear { player?.pause() }
        .alert(
            Text("Naam geven", bundle: .module),
            isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })
        ) {
            TextField(text: $name) { Text("Naam", bundle: .module) }
            Button { saveName() } label: { Text("Bewaren", bundle: .module) }
            Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
        } message: {
            Text("De naam komt overal in deze opname te staan.", bundle: .module)
        }
        .confirmationDialog(
            Text("Is dit dezelfde persoon?", bundle: .module),
            isPresented: Binding(get: { sameName != nil }, set: { if !$0 { sameName = nil } }),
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

    private func askName(_ speaker: UInt32) {
        name = transcript?.speakers.first { $0.id == speaker }?.name ?? ""
        naming = speaker
    }

    private func saveName() {
        guard let speaker = naming else { return }
        let typed = name
        Task {
            if let other = await model.renameSpeaker(recording.id, speaker: speaker, to: typed, undo: undoManager) {
                // Quote the name as the other speaker has it ("Anna", not "anna").
                let existing = model.transcripts[recording.id]?.speakers.first { $0.id == other }?.name
                sameName = (speaker, other, existing ?? typed.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    private func merge(_ same: (speaker: UInt32, other: UInt32, name: String)) {
        Task { await model.mergeSpeakers(recording.id, from: same.speaker, into: same.other, undo: undoManager) }
    }

    private func keepApart(_ same: (speaker: UInt32, other: UInt32, name: String)) {
        Task {
            await model.renameSpeaker(recording.id, speaker: same.speaker, to: same.name, force: true, undo: undoManager)
        }
    }

    private var speakerActions: SpeakerActions? {
        guard let transcript else { return nil }
        let model = model, id = recording.id, undo = undoManager
        return SpeakerActions(
            transcript: transcript,
            rename: { askName($0) },
            move: { paragraph, speaker in
                Task { await model.setSpeaker(id, of: paragraph, to: speaker, undo: undo) }
            },
            give: { first, count, speaker in
                Task { await model.giveWords(id, first: first, count: count, to: speaker, undo: undo) }
            })
    }

    /// The title, which is changed by typing in it, and the facts.
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if recording.isDamaged == true {
                Text("Onleesbare opname", bundle: .module).font(.title2.weight(.semibold))
            } else {
                CommitField(
                    value: recording.title, prompt: Text("Naam van de opname", bundle: .module),
                    font: .title2.weight(.semibold)
                ) { model.rename(recording.id, to: $0, undo: undoManager) }
                .help(Text("Klik om de naam te wijzigen", bundle: .module))
            }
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
        }
    }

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
                    TranscriptView(
                        paragraphs: transcriptParagraphs(transcript: transcript), player: player,
                        speakers: speakerActions,
                        fix: FixActions(model: model, recording: recording.id, player: player, undo: undoManager),
                        suggested: Set(suggestions.flatMap(\.words)),
                        // Until it is taken over or ignored, or the cards are closed.
                        looking: showSuggestions ? suggestions.first { $0.id == looking }?.words : nil,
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
                RecordingView(model: model, active: active)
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

struct PlayerBar: View {
    let player: PlayerModel
    @State private var scrubbing: Double?

    var body: some View {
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
    }
}
