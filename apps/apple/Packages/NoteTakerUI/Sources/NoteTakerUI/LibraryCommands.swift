import SttKit
import SwiftUI

/// The Archief menu (mockup 13): everything the toolbar and the sheet do, with its keys. The keys
/// are only here, so the toolbar and the recording screen have none of their own. ⌥ makes an
/// action the prepared version of it (⌘R records at once, ⌥⌘R prepares first).
public struct LibraryCommands: Commands {
    let model: AppModel
    let window: String
    @Environment(\.openWindow) private var openWindow

    /// `window` is the id of the library's window. Every item brings it up first: closed, the app
    /// keeps running, and a recording, a file panel or the sheet would otherwise start unseen.
    public init(model: AppModel, window: String) {
        self.model = model
        self.window = window
    }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            // A view, so its titles and enabled states follow the model (Observation tracks a
            // view's body).
            LibraryMenu(model: model) { openWindow(id: window) }
        }
    }
}

/// The items of the Archief menu.
private struct LibraryMenu: View {
    let model: AppModel
    /// Shows the library's window (opens it again when it was closed, else brings it to the front).
    let showLibrary: () -> Void

    var body: some View {
        Group {
            // While the sheet is shown, nothing here starts or opens something else under it.
            let sheet = model.prepare != nil
            // The library is shown: not during the one-time setup, or in a second copy of the app.
            let library = model.setup == .ready && !model.libraryInUse && !sheet
            let context = model.currentContext.name
            let record = model.canRecord && library
            Button { showLibrary(); Task { await model.startRecording() } } label: {
                Text("Opnemen in \(context)", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!record)
            Button { showLibrary(); model.prepareRecording(meeting: false) } label: {
                Text("Opname voorbereiden…", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(!record)
            Button { showLibrary(); Task { await model.startRecording(meeting: true) } } label: {
                Text("Vergadering opnemen in \(context)", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!record)
            Button { showLibrary(); model.prepareRecording(meeting: true) } label: {
                Text("Vergadering voorbereiden…", bundle: .module)
            }
            .keyboardShortcut("r", modifiers: [.command, .option, .shift])
            .disabled(!record)

            Divider()
            Button { showLibrary(); model.importRequest = .now } label: { Text("Importeren…", bundle: .module) }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(!library)
            Button { showLibrary(); model.importRequest = .prepare } label: { Text("Import voorbereiden…", bundle: .module) }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!library)

            Divider()
            Button { showLibrary(); model.editWords() } label: { Text("Woorden…", bundle: .module) }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!model.canEditWords)
            Button { showLibrary(); model.chooseDocuments() } label: { Text("Stukken toevoegen…", bundle: .module) }
                .disabled(!model.canChooseDocuments)
            Button {
                // ⌘. also cancels a sheet (a file panel, an alert): under one it does that, never
                // stops the recording.
                #if os(macOS)
                if sheetShown {
                    NSApplication.shared.sendAction(#selector(NSResponder.cancelOperation(_:)), to: nil, from: nil)
                    return
                }
                #endif
                showLibrary()
                Task { await model.stopRecording() }
            } label: { Text("Stoppen", bundle: .module) }
                .keyboardShortcut(".", modifiers: .command)
                // Not under a sheet: there ⌘. means "close the sheet", not "stop the recording".
                .disabled(model.active == nil || model.active?.isStopping == true || sheet || modalShown)

            Divider()
            Button { showLibrary(); model.newContext(undo: windowUndo) } label: { Text("Nieuwe context", bundle: .module) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!library || model.contexts.isEmpty)
            Button { showLibrary(); model.confirmDeleteContext = model.selection } label: {
                Text("Context verwijderen…", bundle: .module)
            }
            .disabled(!library || !selectionIsADeletableContext)
        }
    }

    /// The window's undo manager, the one its views get: "Nieuwe context" can be undone as from
    /// the sidebar.
    private var windowUndo: UndoManager? {
        #if os(macOS)
        NSApplication.shared.keyWindow?.undoManager
        #else
        nil
        #endif
    }

    /// The library's file panels and messages the model knows about (the others, such as a
    /// recording's delete question, are found by ``sheetShown`` when ⌘. is pressed).
    private var modalShown: Bool {
        model.addDocumentsRequest != nil || model.importRequest != nil || model.saveError != nil
            || model.recordingError != nil || model.documentError != nil || model.lowSpaceWarning
            || model.microphoneDenied || model.confirmDeleteContext != nil
    }

    /// A sheet or modal panel is in front: the key window is one, or has one.
    #if os(macOS)
    private var sheetShown: Bool {
        let app = NSApplication.shared
        guard let key = app.keyWindow else { return app.modalWindow != nil }
        return key.sheetParent != nil || key.attachedSheet != nil || app.modalWindow != nil
    }
    #endif

    private var selectionIsADeletableContext: Bool {
        guard let id = model.selection, model.context(id) != nil else { return false }
        return model.canDeleteContext(id)
    }
}
