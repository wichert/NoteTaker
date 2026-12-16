import SttKit
import SwiftUI

/// Settings (⌘,, mockup 12): one window without tabs while there is one setting. The calendar is
/// off until turned on; turning it on asks the Mac for permission, and without it the switch goes
/// back off with where to allow it.
public struct SettingsView: View {
    let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(isOn: Binding(
                get: { model.useCalendar },
                set: { on in Task { await model.setUseCalendar(on) } }
            )) {
                Text("Agenda gebruiken bij vergaderingen", bundle: .module)
            }
            .toggleStyle(.switch)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                Text("Agenda gebruiken bij vergaderingen", bundle: .module)
                    .fontWeight(.medium)
                Text("Notulist leest de titel, de beschrijving en de namen van de deelnemers van de afspraak die nu bezig is. Die woorden worden alleen voor deze opname gebruikt.", bundle: .module)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.calendarDenied {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text("Zet Notulist aan bij Privacy en beveiliging › Agenda’s.", bundle: .module)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 4)
                    Button { openCalendarSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
                } else {
                    Text("Bij het aanzetten vraagt je Mac om toestemming.", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(width: 520)
        .navigationTitle(Text("Instellingen", bundle: .module))
        .onAppear { model.checkCalendarAccess() }
        #if os(macOS)
        // Back from System Settings: the switch and the note follow what was allowed there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkCalendarAccess()
        }
        #endif
    }

    private func openCalendarSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}
