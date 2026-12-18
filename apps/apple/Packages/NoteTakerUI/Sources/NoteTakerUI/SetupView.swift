import SttKit
import SwiftUI
#if os(iOS)
import Network
import UIKit
#endif

/// First launch: download speech recognition once (mockup 5; on iOS mockups-ios 4a–4c, the button
/// pinned at the bottom).
struct SetupView: View {
    let model: AppModel
    #if os(iOS)
    /// Made once, in `.task`: a `@State` default would make (and start) one for every new value
    /// of the view.
    @State private var network: NetworkWatch?
    @State private var askCellular = false
    @State private var askLimited = false
    @State private var waitingForWifi = false
    @Environment(\.scenePhase) private var phase
    #endif

    var body: some View {
        page
        #if os(iOS)
        // Mockups 4b and 4c: ask before mobile data, and keep the screen on while it downloads.
        .task { if network == nil { network = NetworkWatch() } }
        .alert(Text("Geen wifi", bundle: .module), isPresented: $askCellular) {
            Button {
                // Wifi may have come while this was asked.
                if network?.kind == .wifi { model.downloadModels() } else { waitingForWifi = true }
            } label: { Text("Wachten op wifi", bundle: .module) }
                .keyboardShortcut(.defaultAction)
            Button { model.downloadModels() } label: { Text("Toch downloaden", bundle: .module) }
        } message: {
            Text("Downloaden via mobiele data kost ongeveer 0,5 GB van je bundel.", bundle: .module)
        }
        // On wifi that saves data (Low Data Mode, or a phone's hotspot): waiting for wifi won't
        // help there.
        .alert(Text("Dit netwerk beperkt dataverbruik", bundle: .module), isPresented: $askLimited) {
            Button(role: .cancel) {} label: { Text("Later", bundle: .module) }
            Button { model.downloadModels() } label: { Text("Toch downloaden", bundle: .module) }
        } message: {
            Text("Downloaden kost ongeveer 0,5 GB. Is dit de hotspot van een telefoon, dan gaat dat van die bundel af.", bundle: .module)
        }
        .onChange(of: network?.kind) {
            startIfWaiting()
            restartAfterLeaving()
        }
        .onChange(of: phase) { _, phase in
            if phase == .background, isDownloading { model.downloadLeftBehind = true }
        }
        // A moment after the return, or after a failure: the network seen before leaving may not be
        // the network now (its update may come after the failure). Cancelled when the app leaves
        // again or the screen goes, so it only acts in front.
        .task(id: RestartCheck(phase: phase, failed: failed)) {
            guard phase == .active else { return }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            startIfWaiting()
            restartAfterLeaving()
        }
        .onChange(of: model.setup) { _, setup in
            if setup == .ready { model.downloadLeftBehind = false }
        }
        #endif
    }

    @ViewBuilder private var page: some View {
        #if os(macOS)
        VStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.system(size: 34))
                .foregroundStyle(.tint)
            Text("Notulist klaarmaken", bundle: .module)
                .font(.title2.weight(.medium))
            Text("Dit gebeurt één keer. Daarna werkt alles zonder internet, en je opnames verlaten je Mac nooit.", bundle: .module)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .padding(.bottom, 8)
            content
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        phone
        #endif
    }

    private var isDownloading: Bool { model.setup.isDownloading }

    #if os(iOS)
    private var failed: Bool {
        if case .failed = model.setup { return true }
        return false
    }

    private struct RestartCheck: Equatable {
        let phase: ScenePhase
        let failed: Bool
    }
    #endif

    #if os(iOS)
    /// "Wachten op wifi" was chosen and there is wifi now, with the app in front.
    private func startIfWaiting() {
        guard waitingForWifi, phase == .active, let kind = network?.kind, kind != .mobile else { return }
        waitingForWifi = false
        // Wifi that saves data: ask again, waiting won't help there.
        model.downloadLeftBehind = false
        if kind == .wifi { model.downloadModels() } else { askLimited = true }
    }

    /// The download that went on when the app went away has failed: start it again, once, with
    /// the app in front and the network known (no network: wait for one, then ask as the button
    /// does).
    private func restartAfterLeaving() {
        guard model.downloadLeftBehind, phase == .active, case .failed = model.setup, network?.kind != nil
        else { return }
        model.downloadLeftBehind = false
        download()
    }
    #endif

    private func download() {
        #if os(iOS)
        // Started (or asked about) now: a restart pending from before is done with.
        model.downloadLeftBehind = false
        switch network?.kind {
        case .mobile: askCellular = true; return
        case .limited: askLimited = true; return
        default: break
        }
        #endif
        model.downloadModels()
    }

    #if os(iOS)
    /// Mockups 4a–4c: what it is in the middle (with the progress, while it downloads), and what to
    /// do pinned at the bottom.
    private var phone: some View {
        VStack(spacing: 16) {
            // Large text that doesn't fit scrolls; otherwise it stays in the middle.
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    Spacer(minLength: 16)
                    header
                    Spacer(minLength: 16)
                }
                ScrollView { header.padding(.vertical, 16) }
            }
            // The button is wider than the text above it.
            bottom.frame(maxWidth: Self.maxWidth)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// An iPad's full screen is wide: the text and the button keep to a phone's width.
    private static let maxWidth: CGFloat = 420

    private var header: some View {
        VStack(spacing: 0) {
            Image(systemName: "waveform")
                .font(.system(size: 40))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Notulist klaarmaken", bundle: .module)
                .font(.title2.weight(.semibold))
                .padding(.top, 8)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            Text("Dit gebeurt één keer. Daarna werkt alles zonder internet, en je opnames verlaten je Mac nooit.", bundle: .module)
                .foregroundStyle(.secondary)
            if case .downloading(let p, let started) = model.setup {
                VStack(spacing: 8) {
                    ProgressView(value: p.fraction)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(status(p, started: started, now: context.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.top, 22)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 12)
        .frame(maxWidth: Self.maxWidth)
        .frame(maxWidth: .infinity)
    }

    /// The button and its size (4a, 4b); while it downloads, to keep the app open (4c); after a
    /// failure, what went wrong and "Opnieuw proberen".
    @ViewBuilder private var bottom: some View {
        switch model.setup {
        case .downloading:
            Text("Laat Notulist open tot het klaar is. Het scherm blijft zolang aan.", bundle: .module)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        case .failed(let message):
            VStack(spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button { download() } label: {
                    Text("Opnieuw proberen", bundle: .module).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        default:
            VStack(spacing: 8) {
                Button { download() } label: {
                    Text("Spraakherkenning downloaden", bundle: .module).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                size
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
    #endif

    #if os(macOS)
    @ViewBuilder private var content: some View {
        switch model.setup {
        case .downloading(let p, let started):
            VStack(spacing: 6) {
                ProgressView(value: p.fraction).frame(width: 320)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(status(p, started: started, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        case .failed(let message):
            VStack(spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Button { download() } label: { Text("Opnieuw proberen", bundle: .module) }
                    .buttonStyle(.borderedProminent)
            }
        default:
            VStack(spacing: 8) {
                Button { download() } label: {
                    Text("Spraakherkenning downloaden", bundle: .module).padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                size
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
    #endif

    /// Always the size; on an iPhone also whether it goes through wifi (mockups 4a, 4b).
    @ViewBuilder private var size: some View {
        #if os(iOS)
        if waitingForWifi {
            Text("Ongeveer 0,5 GB · begint zodra er wifi is", bundle: .module)
        } else if network?.kind == .wifi {
            Text("Ongeveer 0,5 GB · via wifi", bundle: .module)
        } else {
            Text("Ongeveer 0,5 GB", bundle: .module)
        }
        #else
        Text("Ongeveer 0,5 GB", bundle: .module)
        #endif
    }

    private func status(_ p: SpeechModels.Progress, started: Date, now: Date) -> String {
        if p.stage == .preparing {
            return String(localized: "Voorbereiden op deze Mac…", bundle: .module)
        }
        let elapsed = now.timeIntervalSince(started)
        guard p.fraction > 0.05, elapsed > 3 else {
            return String(localized: "Spraakherkenning downloaden…", bundle: .module)
        }
        let remaining = elapsed * (1 - p.fraction) / p.fraction
        if remaining < 60 {
            return String(localized: "Spraakherkenning downloaden · nog minder dan een minuut", bundle: .module)
        }
        let minutes = Int((remaining / 60).rounded())
        return String(localized: "Spraakherkenning downloaden · nog ongeveer \(minutes) min", bundle: .module)
    }
}

#if os(iOS)
/// Whether the download would go through wifi or through mobile data.
@MainActor @Observable
final class NetworkWatch {
    enum Kind: Equatable {
        /// Wifi that doesn't count data.
        case wifi
        /// Mobile data (or another costly connection that isn't wifi): ask, or wait for wifi.
        case mobile
        /// Wifi that saves data: Low Data Mode, or a phone's hotspot. Ask; waiting won't help.
        case limited
    }

    /// Nil: no connection (the download says so itself).
    private(set) var kind: Kind?
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let kind: Kind? = if path.status != .satisfied {
                nil
            } else if path.usesInterfaceType(.wifi) {
                path.isExpensive || path.isConstrained ? .limited : .wifi
            } else {
                path.isExpensive || path.isConstrained ? .mobile : .wifi // wired, as good as wifi
            }
            // The queue is .main.
            MainActor.assumeIsolated { self?.kind = kind }
        }
        monitor.start(queue: .main)
    }

    isolated deinit { monitor.cancel() }
}
#endif

#Preview {
    SetupView(model: AppModel(store: RecordingStore(), models: .fake))
}
