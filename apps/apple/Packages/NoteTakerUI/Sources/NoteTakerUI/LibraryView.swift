import SwiftUI

/// The main window: recordings in the sidebar, the selected transcript on the right.
/// M0 shell: the library is empty until import (M1) and recording (M2) exist.
public struct LibraryView: View {
    @State private var search = ""

    public init() {}

    public var body: some View {
        NavigationSplitView {
            List {
                Section(String(localized: "Opnames", bundle: .module)) {}
            }
            .searchable(text: $search, placement: .sidebar, prompt: Text("Zoeken", bundle: .module))
            .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            ContentUnavailableView {
                Label { Text("Nog geen opnames", bundle: .module) } icon: { Image(systemName: "waveform") }
            } description: {
                Text("Opnemen en importeren komen in de volgende versie.", bundle: .module)
            }
        }
    }
}

#Preview {
    LibraryView()
}
