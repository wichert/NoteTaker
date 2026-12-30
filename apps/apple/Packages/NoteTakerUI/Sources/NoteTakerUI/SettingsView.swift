import SttKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Settings (⌘,, mockup 12): one window without tabs, with the calendar and sync (mockups-sync 1). The calendar is
/// off until turned on; turning it on asks the Mac for permission, and without it the switch goes
/// back off with where to allow it. On iOS a sheet from the library's gear (mockups-ios 5a, 5b):
/// the calendar, the self-test and what this app is.
public struct SettingsView: View {
    let model: AppModel
    #if os(iOS)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var selfTest = SelfTestState.idle
    @State private var modelsSize: Int64?
    #endif

    /// Brings the library's window up, to show a context (the Mac).
    private let showLibrary: () -> Void

    public init(model: AppModel, showLibrary: @escaping () -> Void = {}) {
        self.model = model
        self.showLibrary = showLibrary
    }

    public var body: some View {
        #if os(iOS)
        sheet
        #else
        window
        #endif
    }

    #if os(macOS)
    private var window: some View {
        VStack(alignment: .leading, spacing: 18) {
            calendar
            if model.offersSync {
                Divider()
                SyncSettings(model: model) { id in
                    model.selection = id
                    showLibrary()
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(width: 520)
        .navigationTitle(Text("Instellingen", bundle: .module))
        .onAppear {
            model.checkCalendarAccess()
            // Not cut off when the window closes: a refusal is only known after a while.
            Task { await model.checkLocalNetwork() }
        }
        // Back from System Settings: the switches and the notes follow what was allowed there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.checkCalendarAccess()
            Task { await model.checkLocalNetwork() }
        }
    }

    private var calendar: some View {
        HStack(alignment: .top, spacing: 12) {
            Toggle(isOn: Binding(
                get: { model.useCalendar },
                set: { on in Task { await model.setUseCalendar(on) } }
            )) {
                Text("Agenda gebruiken", bundle: .module)
            }
            .toggleStyle(.switch)
            .labelsHidden()
            VStack(alignment: .leading, spacing: 4) {
                Text("Agenda gebruiken", bundle: .module)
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
    }
    #endif

    private func openCalendarSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
        #else
        // The app's own page in Settings, where its calendar access is.
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    #if os(iOS)
    private var useCalendar: Binding<Bool> {
        Binding(get: { model.useCalendar }, set: { on in Task { await model.setUseCalendar(on) } })
    }

    private var sheet: some View {
        NavigationStack {
            Form {
                calendarSection
                if model.offersSync {
                    SyncSettings(model: model) { id in
                        model.selection = id
                        dismiss()
                    }
                }
                checkSection
                aboutSection
            }
            .navigationTitle(Text("Instellingen", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Text("Klaar", bundle: .module) }
                }
            }
        }
        .modifier(SyncQuestions(model: model))
        // What is changed here may not be saved, and the library can't say so under this sheet.
        .modifier(RecordingAlerts(model: model))
        .onAppear {
            model.checkCalendarAccess()
            Task { await model.checkLocalNetwork() }
        }
        // Back from Settings: the switches and the notes follow what was allowed there.
        .onChange(of: phase) { _, phase in
            guard phase == .active else { return }
            model.checkCalendarAccess()
            Task { await model.checkLocalNetwork() }
        }
        .task { modelsSize = await model.modelsSize() }
    }

    /// Mockup 5a; 5b without the permission: where to allow it, and a way there.
    private var calendarSection: some View {
        Section {
            Toggle(isOn: useCalendar) { Text("Agenda gebruiken", bundle: .module) }
            if model.calendarDenied {
                Label {
                    Text("Zet Notulist aan bij Privacy en beveiliging › Agenda’s.", bundle: .module)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                Button { openCalendarSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
            }
        } footer: {
            // One paragraph, as in the mockup.
            let explanation = String(localized: "Notulist leest de titel, de beschrijving en de namen van de deelnemers van de afspraak die nu bezig is. Die woorden worden alleen voor deze opname gebruikt.", bundle: .module)
            if model.calendarDenied {
                Text(verbatim: explanation)
            } else {
                Text(verbatim: explanation + " " + String(localized: "Bij het aanzetten vraagt je Mac om toestemming.", bundle: .module))
            }
        }
    }

    /// "Controle": the Mac's self-test, with its outcome in the list.
    private var checkSection: some View {
        Section {
            Button { runSelfTest() } label: { Text("Zelftest uitvoeren", bundle: .module) }
                .disabled(selfTest == .running || !model.canRunSelfTest)
            switch selfTest {
            case .idle:
                EmptyView()
            case .running:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Zelftest loopt…", bundle: .module).foregroundStyle(.secondary)
                }
            case .done(let result):
                SelfTestOutcome(passed: result.passed) {
                    Text("\(result.segments) fragmenten, \(result.words) woorden in \(result.seconds, format: .number.precision(.fractionLength(1))) s", bundle: .module)
                }
            case .failed(let message):
                SelfTestOutcome(passed: false) { Text(verbatim: message) }
            }
        } header: {
            Text("Controle", bundle: .module)
        } footer: {
            Text("Kijkt of alles van Notulist goed samenwerkt. Dit duurt een paar seconden.", bundle: .module)
        }
    }

    /// "Over Notulist": the version, the size of speech recognition (when known), and that
    /// nothing leaves the device.
    private var aboutSection: some View {
        Section {
            if let version = AppVersion.text(Bundle.main.infoDictionary) {
                LabeledContent {
                    Text(verbatim: version)
                } label: {
                    Text("Versie", bundle: .module)
                }
            }
            if let modelsSize {
                LabeledContent {
                    Text(modelsSize, format: .byteCount(style: .file))
                } label: {
                    Text("Spraakherkenning", bundle: .module)
                }
            }
        } header: {
            Text("Over Notulist", bundle: .module)
        } footer: {
            if model.staysHere {
                Label {
                    Text("Alles blijft op deze Mac. Notulist stuurt niets naar internet.", bundle: .module)
                } icon: {
                    Image(systemName: "lock.fill")
                }
            }
        }
    }

    /// Runs on after the sheet closes; its outcome shows if this view is still there.
    private func runSelfTest() {
        selfTest = .running
        Task {
            do {
                selfTest = .done(try await SelfTest.run())
            } catch {
                selfTest = .failed(error.localizedDescription)
            }
        }
    }
    #endif
}

/// Where the iOS self-test row is.
enum SelfTestState: Equatable {
    case idle
    case running
    case done(SelfTest.Result)
    case failed(String)
}

#if os(iOS)
/// "Alles werkt" or "Er klopt iets niet", with the numbers (or what went wrong) under it.
private struct SelfTestOutcome<Detail: View>: View {
    let passed: Bool
    @ViewBuilder let detail: Detail

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(passed ? "Alles werkt" : "Er klopt iets niet", bundle: .module)
                detail
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(passed ? .green : .red)
        }
        .accessibilityElement(children: .combine)
    }
}
#endif

/// The app's version for "Over Notulist": the marketing version and the build, "1.0 (412)".
enum AppVersion {
    static func text(_ info: [String: Any]?) -> String? {
        guard let short = info?["CFBundleShortVersionString"] as? String, !short.isEmpty else { return nil }
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty, build != short else { return short }
        return "\(short) (\(build))"
    }
}
