import SwiftUI

/// Text that is edited in place and handed to `commit` on Return or when the field loses focus.
struct CommitField: View {
    let value: String
    let prompt: Text
    var font: Font = .body
    let commit: (String) -> Void
    @State private var draft = ""
    /// Typed in since it was last saved. Known at once, while `focused` comes with a later update.
    @State private var isTyped = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField(text: Binding(get: { draft }, set: type), prompt: prompt) { prompt }
            .labelsHidden()
            .textFieldStyle(.plain)
            .font(font)
            .focused($focused)
            .onAppear { draft = value }
            .onChange(of: value) { _, new in if !focused { draft = new } }
            .onChange(of: focused) { _, now in if !now { save() } }
            .onSubmit(save)
            // Gone while someone types in it (a word list shown by document gets other rows).
            .onDisappear { if isTyped { save() } }
    }

    private func type(_ text: String) {
        if text != draft { isTyped = true }
        draft = text
    }

    private func save() {
        isTyped = false
        if draft != value { commit(draft) }
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft = value }
    }
}
