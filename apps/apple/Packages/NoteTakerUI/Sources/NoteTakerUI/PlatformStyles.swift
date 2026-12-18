import SwiftUI

extension View {
    /// A button that reads as a link: AppKit's link style on the Mac; plain tinted text on iOS,
    /// which has no link style.
    func linkButtonStyle() -> some View {
        #if os(macOS)
        buttonStyle(.link)
        #else
        buttonStyle(.borderless)
        #endif
    }
}

extension View {
    /// Edit > Delete and the Delete key on the Mac. iOS has no delete command: there the context
    /// menus (and swipe actions) delete.
    func onDeleteKey(perform action: @escaping () -> Void) -> some View {
        #if os(macOS)
        onDeleteCommand(perform: action)
        #else
        self
        #endif
    }
}

extension View {
    /// A checkbox on the Mac; iOS has none, so a switch there.
    func checkboxToggleStyle() -> some View {
        #if os(macOS)
        toggleStyle(.checkbox)
        #else
        toggleStyle(.switch)
        #endif
    }
}

extension Visibility {
    /// A question's title (a `confirmationDialog`'s `titleVisibility`): shown on iOS too, which
    /// leaves it out by default; the Mac's default.
    static var questionTitle: Visibility {
        #if os(iOS)
        .visible
        #else
        .automatic
        #endif
    }
}
