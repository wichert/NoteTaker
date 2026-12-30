import SttKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// What a person sees of sync (ADR 0012, mockups-sync): the settings, a context's and a
/// recording's privacy, the questions, and what a recording's page says. All of it is there only
/// when the build can sync (``AppModel/offersSync``).

// MARK: - Settings (1)

/// "Synchroniseren via iCloud": the switch and how it goes, this device's name, and the contexts.
struct SyncSettings: View {
    let model: AppModel
    /// Shows a context's page.
    let show: (UUID) -> Void

    private var isOn: Binding<Bool> {
        Binding(get: { model.syncOutline.isOn }, set: { on in Task { await model.setSync(on: on) } })
    }

    var body: some View {
        #if os(iOS)
        sections
        #else
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Toggle(isOn: isOn) { Text("Synchroniseren via iCloud", bundle: .module) }
                    .toggleStyle(.switch)
                    .labelsHidden()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Synchroniseren via iCloud", bundle: .module).fontWeight(.medium)
                    SyncState(status: model.syncStatus)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.localNetworkDenied { nearbyNote }
                }
                Spacer(minLength: 0)
            }
            if let device = model.device {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Naam van dit apparaat", bundle: .module)
                        Spacer()
                        nameField(device)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.background, in: RoundedRectangle(cornerRadius: 6))
                            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                            .frame(maxWidth: 220)
                    }
                    Text("Zo heet het op je andere apparaten.", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Contexten", bundle: .module).font(.headline)
                contextList
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Privacy", bundle: .module).font(.headline)
                Text(verbatim: Self.privacy)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #endif
    }

    /// What is true of iCloud, and what others nearby can see (ADR 0012 sections 1 and 4).
    static var privacy: String {
        String(localized: "Wat synchroniseert, staat in je eigen iCloud. Wij kunnen er niet bij. Apple kan er niet bij als in iCloud ‘Geavanceerde gegevensbeveiliging’ aanstaat.", bundle: .module)
            + " " + String(localized: "Mensen in de buurt kunnen zien dat er een apparaat opneemt, maar niet wat.", bundle: .module)
    }

    private func nameField(_ device: RecordingDevice) -> some View {
        CommitField(value: device.name, prompt: Text("Naam van dit apparaat", bundle: .module)) {
            model.setDeviceName($0)
        }
    }

    /// The system doesn't let the app see other devices.
    private var nearbyNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                Text("Notulist kan niet zien of een ander apparaat opneemt. Zet Notulist aan bij Privacy en beveiliging › Lokaal netwerk.", bundle: .module)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { Self.openNetworkSettings() } label: { Text("Systeeminstellingen openen", bundle: .module) }
        }
        .padding(.top, 4)
    }

    private static func openNetworkSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
            NSWorkspace.shared.open(url)
        }
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #endif
    }

    private func contextRow(_ context: RecordingContext) -> some View {
        Button { show(context.id) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: context.name).foregroundStyle(Color.primary).lineLimit(1)
                    Text("\(model.recordings(in: context.id).count) opnames", bundle: .module)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Group {
                    if context.sync == true {
                        Label { Text("Synchroniseert", bundle: .module) } icon: { Image(systemName: "icloud") }
                    } else {
                        Label { Text("Alleen op deze Mac", bundle: .module) } icon: { Image(systemName: "lock") }
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    #if os(macOS)
    /// At most a handful at a time: the window has no scroll view of its own.
    private var contextList: some View {
        let contexts = model.sidebarContexts
        let rows = VStack(spacing: 0) {
            ForEach(contexts) { context in
                contextRow(context).padding(.horizontal, 10).padding(.vertical, 7)
                if context.id != contexts.last?.id { Divider().padding(.leading, 10) }
            }
        }
        return Group {
            if contexts.count > 5 { ScrollView { rows }.frame(height: 220) } else { rows }
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
    #else
    @ViewBuilder private var sections: some View {
        Section {
            Toggle(isOn: isOn) { Text("Synchroniseren via iCloud", bundle: .module) }
            if model.localNetworkDenied { nearbyNote }
        } footer: {
            SyncState(status: model.syncStatus)
        }
        if let device = model.device {
            Section {
                LabeledContent {
                    nameField(device).multilineTextAlignment(.trailing).submitLabel(.done)
                } label: {
                    Text("Naam van dit apparaat", bundle: .module)
                }
            } footer: {
                Text("Zo heet het op je andere apparaten.", bundle: .module)
            }
        }
        Section {
            ForEach(model.sidebarContexts) { contextRow($0) }
        } header: {
            Text("Contexten", bundle: .module)
        } footer: {
            Text(verbatim: Self.privacy)
        }
    }
    #endif
}

/// The line under the switch: how sync goes, or why it stopped.
struct SyncState: View {
    let status: SyncStatus

    var body: some View {
        switch status.stopped {
        case .dataDeleted?:
            Text("De gegevens in iCloud zijn verwijderd. Je opnames op deze Mac staan er nog.", bundle: .module)
        case .otherAccount?:
            Text("Er is iemand anders ingelogd bij iCloud. Je opnames op deze Mac staan er nog.", bundle: .module)
        case nil:
            if status.isOn, status.needsUpdate {
                Text("Werk Notulist bij om verder te synchroniseren.", bundle: .module)
            } else {
                phase
            }
        }
    }

    @ViewBuilder private var phase: some View {
        switch status.phase {
        case .off:
            Text("Opnames en woorden van de contexten die je kiest, staan dan op al je apparaten.", bundle: .module)
        case .busy(let left):
            if left > 0 {
                Text("Bezig: \(left) opnames", bundle: .module)
            } else {
                Text("Bezig…", bundle: .module)
            }
        case .upToDate(let at):
            let time = Calendar.current.isDateInToday(at) ? at.formatted(date: .omitted, time: .shortened) : Formatting.dayAndTime(at)
            Text("Bijgewerkt: \(time)", bundle: .module)
        case .signedOut:
            Text("Je bent niet ingelogd bij iCloud.", bundle: .module)
        case .offline:
            Text("Geen internetverbinding. Notulist synchroniseert zodra het kan.", bundle: .module)
        case .full:
            Text("iCloud is vol. Nieuwe opnames blijven op deze Mac.", bundle: .module)
        case .failed:
            Text("Synchroniseren lukt nu niet. Notulist probeert het straks opnieuw.", bundle: .module)
        }
    }
}

// MARK: - A context's privacy (2)

/// The switch "Alleen op dit apparaat bewaren", with what it means as it is now.
struct ContextPrivacyRows: View {
    let model: AppModel
    let context: RecordingContext

    static func explanation(_ context: RecordingContext, in model: AppModel) -> String {
        guard context.sync != true else {
            return String(localized: "Opnames en woorden van deze context worden via iCloud gesynchroniseerd met je andere apparaten.", bundle: .module)
        }
        return String(localized: "Opnames en woorden van deze context worden niet gesynchroniseerd.", bundle: .module)
            + exceptions(in: context.id, model)
    }

    /// The recordings that sync by their own setting, whatever the context does.
    static func exceptions(in context: UUID, _ model: AppModel) -> String {
        let count = model.syncingByThemselves(in: context)
        return count == 0 ? "" : " " + String(localized: "\(count) opnames met een eigen instelling synchroniseren wel.", bundle: .module)
    }

    var toggle: some View {
        Toggle(isOn: Binding(
            get: { context.sync != true }, set: { model.choose(private: $0, forContext: context.id) }
        )) {
            Text("Alleen op dit apparaat bewaren", bundle: .module)
        }
    }

    var body: some View { toggle }
}

/// Sync is off in the settings, so what is chosen here doesn't happen yet; with the way there.
private struct SyncIsOff: View {
    #if os(iOS)
    @Environment(\.libraryActions) private var actions
    #endif

    var body: some View {
        HStack(spacing: 6) {
            Text("Synchroniseren staat uit.", bundle: .module).foregroundStyle(.secondary)
            #if os(macOS)
            SettingsLink { Text("Instellingen…", bundle: .module) }.linkButtonStyle()
            #else
            Button { actions?.showSettings() } label: { Text("Instellingen…", bundle: .module) }.linkButtonStyle()
            #endif
        }
    }
}

/// On the context's page of the split view. No fixedSize here, as on the rest of that page.
struct ContextPrivacy: View {
    let model: AppModel
    let context: RecordingContext

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Privacy", bundle: .module).font(.headline)
            HStack {
                ContextPrivacyRows(model: model, context: context)
                    .toggleStyle(.switch)
                    #if os(macOS)
                    .controlSize(.small)
                    #endif
                    .fixedSize()
                Spacer(minLength: 0)
            }
            Text(verbatim: ContextPrivacyRows.explanation(context, in: model))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !model.syncOutline.isOn { SyncIsOff().font(.caption) }
        }
        .padding(.top, 4)
    }
}

/// The same in the iPhone's list.
struct ContextPrivacySection: View {
    let model: AppModel
    let context: RecordingContext

    var body: some View {
        Section {
            ContextPrivacyRows(model: model, context: context)
            if !model.syncOutline.isOn { SyncIsOff() }
        } header: {
            Text("Privacy", bundle: .module)
        } footer: {
            // The device's own backup is not ours to leave them out of.
            let explanation = ContextPrivacyRows.explanation(context, in: model)
            if context.sync == true {
                Text(verbatim: explanation)
            } else {
                Text(verbatim: explanation + " " + String(localized: "De reservekopie van dit apparaat in iCloud bevat je opnames wel.", bundle: .module))
            }
        }
    }
}

// MARK: - A recording's privacy (4)

/// "Privacy ▸" in a recording's menu: as its context, or its own.
struct RecordingPrivacyPicker: View {
    let model: AppModel
    let recording: Recording

    var body: some View {
        Picker(selection: Binding(
            get: { recording.sync }, set: { model.choose($0, forRecording: recording.id) }
        )) {
            Group {
                if model.context(of: recording).sync == true {
                    Text("Zoals de context (synchroniseert)", bundle: .module)
                } else {
                    Text("Zoals de context (alleen op dit apparaat)", bundle: .module)
                }
            }
            .tag(Bool?.none)
            Text("Alleen op dit apparaat bewaren", bundle: .module).tag(Bool?.some(false))
            Text("Synchroniseren via iCloud", bundle: .module)
                .tag(Bool?.some(true))
                .selectionDisabled(!model.syncOutline.isOn)
        } label: {
            Label { Text("Privacy", bundle: .module) } icon: { Image(systemName: "hand.raised") }
        }
        .pickerStyle(.menu)
        .disabled(recording.isDamaged == true)
    }
}

/// A context that syncs, in a list.
struct CloudIcon: View {
    var body: some View {
        Image(systemName: "icloud")
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("Synchroniseert", bundle: .module))
            .help(Text("Synchroniseert", bundle: .module))
    }
}

/// A context in a menu that puts a recording in it: with a cloud when that sends it to iCloud.
struct ContextChoice: View {
    let model: AppModel
    let context: RecordingContext

    var body: some View {
        if model.inCloud(context) {
            Label { Text(verbatim: context.name) } icon: { Image(systemName: "icloud") }
        } else {
            Text(verbatim: context.name)
        }
    }
}

/// Where it stays, or that it doesn't: under a recording being made, and under the iPhone's list.
struct PrivacyLabel: View {
    let inCloud: Bool

    var body: some View {
        if inCloud {
            Label { Text("Synchroniseert via iCloud", bundle: .module) } icon: { Image(systemName: "icloud") }
        } else {
            Label { Text("Alles blijft op deze Mac", bundle: .module) } icon: { Image(systemName: "lock.fill") }
        }
    }
}

// MARK: - Questions (3, 8)

/// Before something is taken out of iCloud, and about two contexts with one name.
struct SyncQuestions: ViewModifier {
    @Bindable var model: AppModel
    /// Whether this view asks them now: on iOS the settings lie over the library.
    var shown: () -> Bool = { true }

    /// Not in the middle of a recording or another sheet: it can wait.
    private var same: AppModel.SameContext? {
        guard shown(), model.syncOutline.isOn, model.active == nil, model.prepare == nil, model.confirmPrivate == nil else { return nil }
        return model.sameContext
    }

    /// With sync off nothing is taken out until it is on again.
    private func privateMessage(_ choice: AppModel.PrivateChoice) -> String {
        let copy = model.syncOutline.isOn
            ? String(localized: "De kopie in iCloud wordt verwijderd. Wat al op je andere apparaten staat, blijft daar.", bundle: .module)
            : String(localized: "De kopie in iCloud wordt verwijderd zodra synchroniseren weer aanstaat. Wat al op je andere apparaten staat, blijft daar.", bundle: .module)
        guard case .context(let id) = choice else { return copy }
        return copy + ContextPrivacyRows.exceptions(in: id, model)
    }

    private var privateName: String {
        switch model.confirmPrivate {
        case .context(let id)?: model.context(id)?.name ?? ""
        case .recording(let id, _)?, .move(let id, _)?: model.recording(id)?.title ?? ""
        case nil: ""
        }
    }

    func body(content: Content) -> some View {
        content
            .alert(
                Text("„\(privateName)” alleen op deze Mac bewaren?", bundle: .module),
                isPresented: Binding(
                    get: { shown() && model.confirmPrivate != nil }, set: { if !$0, shown() { model.confirmPrivate = nil } }),
                presenting: model.confirmPrivate
            ) { choice in
                Button { Task { await model.makePrivate(choice) } } label: { Text("Alleen op deze Mac", bundle: .module) }
                Button(role: .cancel) {} label: { Text("Annuleren", bundle: .module) }
            } message: { choice in
                Text(verbatim: privateMessage(choice))
            }
            .alert(
                Text("Is dit dezelfde context?", bundle: .module),
                isPresented: Binding(get: { same != nil }, set: { _ in }), presenting: same
            ) { same in
                Button { model.mergeContexts(same) } label: { Text("Samenvoegen", bundle: .module) }
                Button { model.keepContextsApart(same) } label: { Text("Apart houden", bundle: .module) }
            } message: { same in
                if same.here.sync == true {
                    Text("„\(same.here.name)” bestaat ook op een ander apparaat. Samenvoegen zet de opnames en woorden bij elkaar.", bundle: .module)
                } else {
                    Text("„\(same.here.name)” bestaat ook op een ander apparaat. Samenvoegen zet de opnames en woorden bij elkaar. Wat er op deze Mac in staat, synchroniseert dan ook.", bundle: .module)
                }
            }
    }
}

// MARK: - A recording's page (5, 6, 7)

/// In the player's place while the sound is still on another device.
struct MissingSoundBar: View {
    let model: AppModel
    let recording: Recording

    private var isComing: Bool {
        if case .busy = model.syncStatus.phase { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 8) {
            if !model.inCloud(recording) {
                Image(systemName: "speaker.slash")
                Text("Het geluid staat niet op deze Mac.", bundle: .module)
            } else if isComing {
                ProgressView().controlSize(.small)
                Text("Geluid wordt opgehaald…", bundle: .module)
            } else {
                Image(systemName: "icloud.and.arrow.down")
                Text("Geluid nog niet opgehaald", bundle: .module)
                Button { Task { await model.fetchSounds() } } label: { Text("Opnieuw", bundle: .module) }
                    .linkButtonStyle()
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        #if os(iOS)
        .frame(minHeight: 54)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        #else
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        #endif
    }
}

/// "Tegelijk opgenomen met Wichert's iPhone", with a way to that recording.
struct SameTimeNotes: View {
    let model: AppModel
    let recording: Recording

    var body: some View {
        let others = model.offersSync ? model.recordedAtTheSameTime(as: recording) : []
        if !others.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(others) { other in
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.on.rectangle").foregroundStyle(.secondary)
                        Text("Tegelijk opgenomen met \(other.device?.name ?? "")", bundle: .module).lineLimit(1)
                        Button { model.selection = other.id } label: { Text("Bekijk die opname", bundle: .module) }
                            .linkButtonStyle()
                        Spacer(minLength: 0)
                    }
                }
            }
            .font(.callout)
            .padding(.bottom, 8)
        }
    }
}

/// On the recording screen: another device was found too late to stop this one.
struct AlsoRecordingNote: View {
    let device: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            Text("\(device) neemt ook op", bundle: .module)
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }
}

/// Holds back what other devices changed while a speaker is named (`asking`) or a menu is open:
/// the numbers of speakers and the places of words on screen are those of the text as it is now.
struct EditingSpeakers: ViewModifier {
    let model: AppModel
    let recording: UUID
    let asking: Bool
    @State private var held = false
    #if os(macOS)
    @State private var menuOpen = false
    #endif

    private var editing: Bool {
        #if os(macOS)
        asking || menuOpen
        #else
        asking
        #endif
    }

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in menuOpen = true }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in menuOpen = false }
            #endif
            .onChange(of: editing) { _, now in hold(now) }
            .onDisappear { hold(false) }
    }

    private func hold(_ on: Bool) {
        guard on != held else { return }
        held = on
        if on { model.beginEditing(recording) } else { model.endEditing(recording) }
    }
}
