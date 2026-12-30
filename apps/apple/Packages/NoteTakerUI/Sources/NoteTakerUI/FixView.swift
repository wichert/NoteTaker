import SttKit
import SwiftUI

/// Selected words of a transcript, to fix.
struct FixRequest: Equatable {
    /// The words touched by the selection, by place among all the transcript's words.
    var first: UInt32
    var count: UInt32
    /// The parts of the first and last word outside the selection ("," after "audio,").
    var prefix: String
    var suffix: String
    /// The selected text.
    var wrong: String

    /// The fix when the selection is to read `typed`.
    func edit(_ typed: String) -> Edit {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return Edit(first: first, count: count, text: prefix + typed + suffix, wrong: wrong, right: typed)
    }
}

/// What a fix needs from the recording's screen.
struct FixActions {
    let model: AppModel
    let recording: UUID
    let player: PlayerModel?
    let undo: UndoManager?
}

/// "Verbeteren naar …": what the selected words should say, the other places with the same
/// mistake (to fix too or not), and where to remember it: this recording or its context (mockups 3
/// and 14).
struct FixView: View {
    let actions: FixActions
    let request: FixRequest
    let close: () -> Void

    @State private var text: String
    @State private var search: CorrectionSearch?
    @State private var searching = false
    @State private var checked: Set<UInt32> = []
    @State private var showAll = false
    @State private var remember: AppModel.Remember
    @FocusState private var focused: Bool

    private static let shown = 3

    init(actions: FixActions, request: FixRequest, close: @escaping () -> Void) {
        self.actions = actions
        self.request = request
        self.close = close
        _text = State(initialValue: request.wrong)
        _remember = State(initialValue: actions.model.firstRemember(for: actions.recording))
    }

    private var edit: Edit { request.edit(text) }
    private var changed: Bool { edit.text != request.prefix + request.wrong + request.suffix }
    /// The search for what is typed now (an older one is not shown).
    private var current: CorrectionSearch? { search?.edit == edit ? search : nil }
    private var proposals: [Proposal] { current?.proposals ?? [] }
    /// The context of the recording, whose word list is one of the places to remember the word.
    private var contextName: String {
        actions.model.recording(actions.recording).map { actions.model.context(of: $0).name } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Verbeteren naar", bundle: .module).font(.headline)
                TextField(text: $text) { Text("Verbeteren naar", bundle: .module) }
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { if changed, !searching { apply(everywhere: !proposals.isEmpty) } }
            }
            if changed { found }
            if changed, AppModel.worthRemembering(wrong: request.wrong, right: edit.right) {
                Picker(selection: $remember) {
                    Text("Niet onthouden", bundle: .module).tag(AppModel.Remember.nowhere)
                    Divider()
                    Text("Deze opname", bundle: .module).tag(AppModel.Remember.recording)
                    Text(verbatim: contextName).tag(AppModel.Remember.context)
                } label: {
                    Text("Onthouden in", bundle: .module)
                }
                .fixedSize()
            }
            HStack {
                Spacer()
                if proposals.isEmpty {
                    Button { close() } label: { Text("Annuleren", bundle: .module) }
                        .keyboardShortcut(.cancelAction)
                    Button { apply(everywhere: false) } label: { Text("Verbeteren", bundle: .module) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!changed)
                } else {
                    Button { apply(everywhere: false) } label: { Text("Alleen hier", bundle: .module) }
                    Button { apply(everywhere: true) } label: {
                        Text("\(checked.count + 1) plekken verbeteren", bundle: .module)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(searching)
                }
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            focused = true
            actions.model.beginEditing(actions.recording)
        }
        .onDisappear { actions.model.endEditing(actions.recording) }
        .task(id: edit) { await find() }
    }

    /// "Ook gevonden op 5 andere plekken", with a row per place.
    @ViewBuilder private var found: some View {
        if searching && current == nil {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Zoeken in de opname…", bundle: .module).foregroundStyle(.secondary)
            }
        } else if let current {
            if current.proposals.isEmpty {
                Text("Nergens anders gevonden.", bundle: .module).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Ook gevonden op \(current.proposals.count) andere plekken", bundle: .module)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if current.proposals.count > Self.shown {
                            let all = checked.count == current.proposals.count
                            Button {
                                checked = all ? [] : Set(current.proposals.map(\.id))
                            } label: {
                                all
                                    ? Text("Niets aanvinken", bundle: .module) : Text("Alles aanvinken", bundle: .module)
                            }
                            .linkButtonStyle()
                        }
                    }
                    let rows = showAll ? current.proposals : Array(current.proposals.prefix(Self.shown))
                    ForEach(rows, id: \.id) { row($0) }
                    if !showAll, current.proposals.count > Self.shown {
                        Button { showAll = true } label: {
                            Text("en nog \(current.proposals.count - Self.shown)", bundle: .module)
                        }
                        .linkButtonStyle()
                    }
                }
            }
        }
    }

    private func row(_ p: Proposal) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle(isOn: Binding(
                get: { checked.contains(p.id) },
                set: { if $0 { checked.insert(p.id) } else { checked.remove(p.id) } }
            )) { EmptyView() }
            .labelsHidden()
            #if os(macOS)
            .checkboxToggleStyle()
            #endif
            Text(verbatim: Formatting.clock(p.start))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(Self.context(p))
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let player = actions.player {
                Button { player.play(from: p.start) } label: {
                    Label { Text("Beluisteren", bundle: .module) } icon: { Image(systemName: "play.circle") }
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(Text("Beluisteren", bundle: .module))
            }
        }
    }

    /// "…met **fluid audio** gewerkt…"
    static func context(_ p: Proposal) -> AttributedString {
        var out = AttributedString(p.before.isEmpty ? "" : "…\(p.before) ")
        var words = AttributedString(p.oldText)
        words.inlinePresentationIntent = .stronglyEmphasized
        out += words
        out += AttributedString(p.after.isEmpty ? "" : " \(p.after)…")
        return out
    }

    private func find() async {
        guard changed, AppModel.worthRemembering(wrong: request.wrong, right: edit.right) else {
            search = nil
            return
        }
        // Wait until typing pauses.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        searching = true
        defer { searching = false }
        let edit = edit
        guard let result = try? await actions.model.searchFix(actions.recording, edit: edit), !Task.isCancelled
        else { return }
        search = result
        checked = Set(result.proposals.filter(\.checked).map(\.id))
        showAll = false
    }

    private func apply(everywhere: Bool) {
        let edit = edit, search = current, accepted = everywhere ? Array(checked) : []
        let remember = AppModel.worthRemembering(wrong: request.wrong, right: edit.right) ? remember : .nowhere
        let actions = actions
        // Until it is made: its places are those of the text it was typed for.
        actions.model.beginEditing(actions.recording)
        Task {
            defer { actions.model.endEditing(actions.recording) }
            await actions.model.applyFix(
                actions.recording, edit: edit, search: everywhere ? search : nil, accepted: accepted,
                remember: remember, undo: actions.undo)
        }
        close()
    }
}
