// ContentView.swift — Main viewer UI (SwiftUI, cross-platform).

import SwiftUI
#if canImport(UIKit)
import UniformTypeIdentifiers
#endif

struct ContentView: View {
    @StateObject private var browser = ServiceBrowser()
    @State private var selectedHost: FluxHost?
    @State private var isConnected = false
    @State private var closedName: String?

    var body: some View {
        Group {
            if let host = selectedHost, isConnected {
                StreamView(host: host, onDisconnect: {
                    closedName = host.displayName
                    withAnimation(.easeInOut(duration: 0.25)) {
                        isConnected = false
                        selectedHost = nil
                    }
                })
                    .transition(.opacity)
            } else {
                HostPickerView(
                    browser: browser,
                    onSelect: { host in
                        selectedHost = host
                        withAnimation(.easeInOut(duration: 0.25)) {
                            isConnected = true
                        }
                    }
                )
                .transition(.opacity)
                .task {
                    // Wait for the screen change, which would talk over this.
                    guard let name = closedName else { return }
                    closedName = nil
                    do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                    VoiceOver.say(ConnectionAnnouncer.Message.disconnected.text(name))
                }
            }
        }
        #if os(iOS)
        .modifier(NarrationOverlay())
        #endif
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }
}

private struct HostRow: View {
    let name: String
    let detail: String
    let online: Bool?

    private var status: LocalizedStringKey {
        switch online {
        case .some(true): "Available"
        case .some(false): "No reply"
        case nil: "Checking"
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "desktopcomputer")
                .font(.title2).foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.headline)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary)
                    .monospacedDigit().lineLimit(2).truncationMode(.middle)
                Label(status, systemImage: online == true ? "checkmark.circle.fill" : "circle.dotted")
                    .font(.caption)
                    .foregroundStyle(online == true ? Color.green : Color.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }
}

struct HostPickerView: View {
    @ObservedObject var browser: ServiceBrowser
    @ObservedObject var saved = SavedHostsStore.shared
    var onSelect: (FluxHost) -> Void

    #if os(macOS)
    @State private var manualHost = ""
    @State private var manualPixelPort = "9000"
    @State private var manualPenPort = "9001"
    #endif
    @State private var renaming: SavedHost?
    @State private var nickname = ""

    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var practicing = false
    @State private var pairing = false
    @State private var showManualConnect = false
    @State private var settings = false
    private var pickerPresented: Bool {
        practicing || pairing || showManualConnect || settings || renaming != nil
    }
    @State private var pickerID = UUID()
    @State private var isSelecting = false

    private func updateShortcut(_ phase: ScenePhase) {
        guard !isSelecting else { return }
        if phase == .active && !pickerPresented {
            HostShortcutRoute.pickers[pickerID] = selectSavedHost
            CompanionBridge.shared.setPicker(pickerID) { host in
                if let host { selectSavedHost(host) }
                else { practicing = true }
            }
        } else {
            removePicker()
        }
    }

    private func removePicker() {
        HostShortcutRoute.pickers[pickerID] = nil
        CompanionBridge.shared.setPicker(pickerID, select: nil)
    }
    #endif

    private func select(_ host: FluxHost) {
        #if os(iOS)
        guard !isSelecting else { return }
        isSelecting = true
        removePicker()
        HostShortcutRoute.sessions.add(browser)
        #endif
        onSelect(host)
    }

    private func selectSavedHost(_ host: SavedHost) {
        select(FluxHost(
            id: host.id,
            name: host.name.isEmpty ? host.host : host.name,
            pixelPort: host.pixelPort,
            penPort: host.penPort,
            version: "saved",
            certSHA256: "",
            endpoint: .hostPort(
                host: .init(host.host),
                port: .init(integerLiteral: host.pixelPort)
            ),
            nickname: host.nickname
        ))
    }

    private func editName(_ host: SavedHost) {
        nickname = host.nickname ?? ""
        renaming = host
    }

    private func refreshHosts() {
        browser.refresh()
        saved.refresh()
    }

    @ViewBuilder private var savedRows: some View {
        if !saved.hosts.isEmpty {
            Section("Saved") {
                ForEach(saved.hosts) { host in
                    Button { selectSavedHost(host) } label: {
                        HostRow(name: host.displayName,
                                detail: host.pixelPort == 9000 && host.penPort == 9001
                                    ? host.host : "\(host.host) · \(host.pixelPort) / \(host.penPort)",
                                online: saved.online[host.id])
                    }
                    .buttonStyle(.plain)
                    .swipeActions(allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            #if os(iOS)
                            if host.pixelPort == 9000 {
                                let account = CompanionKey.viewerAccount(address: host.host)
                                if CompanionKey.remove(account: account) { VerifiedHosts.shared.remove(account) }
                            }
                            ViewReferenceStore.shared.forget(address: host.host, name: host.name)
                            MacBattery.shared.forget(address: host.host, name: host.name)
                            #endif
                            saved.remove(host)
                        } label: {
                            Label("Remove", systemImage: "trash")
                        }
                        Button { editName(host) } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button { editName(host) } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var nearbyRows: some View {
        if !browser.hosts.isEmpty {
            Section("Discovered") {
                ForEach(browser.hosts) { host in
                    Button { select(host) } label: {
                        HostRow(name: host.name,
                                detail: host.version == "unknown" ? "FastPort Host" : "FastPort Host · v\(host.version)",
                                online: true)
                    }.buttonStyle(.plain)
                }
            }
        } else if browser.phase == .unavailable {
            Section {
                Label("Nearby discovery is unavailable. Check Wi-Fi and Local Network access.", systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.secondary)
                Button("Try again", action: refreshHosts)
            }
        }
    }

    #if os(iOS)
    @ViewBuilder private var connectionOptions: some View {
        Section {
            Button { pairing = true } label: {
                HostActionRow(title: "Pair Mac", detail: "Scan a code for audio, commands and more", icon: "qrcode.viewfinder")
            }
            Button { showManualConnect = true } label: {
                HostActionRow(title: "Connect by IP", detail: "Enter an IP address or hostname", icon: "network")
            }
        }
        .buttonStyle(.plain)
        Section {
            Button { practicing = true } label: {
                HostActionRow(title: "Practice gestures", detail: "Try the controls without connecting", icon: "hand.tap")
            }.buttonStyle(.plain)
        }
    }
    #endif

    var body: some View {
        NavigationStack {
            List {
                #if os(iOS)
                if browser.hosts.isEmpty && saved.hosts.isEmpty { HostWelcome() }
                #endif
                savedRows
                nearbyRows
                #if os(iOS)
                connectionOptions
                #else
                // Manual connect section
                Section("Connect by IP") {
                    TextField("Host (IP or hostname)", text: $manualHost)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        TextField("Pixel port", text: $manualPixelPort)
                            .textFieldStyle(.roundedBorder)
                        TextField("Pen port", text: $manualPenPort)
                            .textFieldStyle(.roundedBorder)
                    }
                    Button("Connect") {
                        let address = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !address.isEmpty,
                              let pp = UInt16(manualPixelPort), pp > 0,
                              let penP = UInt16(manualPenPort), penP > 0 else { return }
                        let host = FluxHost(
                            id: "\(address):\(pp)",
                            name: address,
                            pixelPort: pp,
                            penPort: penP,
                            version: "manual",
                            certSHA256: "",
                            endpoint: .hostPort(host: .init(address), port: .init(integerLiteral: pp))
                        )
                        select(host)
                    }
                    .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (UInt16(manualPixelPort) ?? 0) == 0 || (UInt16(manualPenPort) ?? 0) == 0)
                }
                #endif
            }
            .navigationTitle(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "OpenBench")
            .onAppear { saved.refresh() }
            .alert("Rename Mac", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            ), presenting: renaming) { host in
                TextField("Mac name (optional)", text: $nickname)
                Button("Save") { saved.rename(host, to: nickname) }
                    .disabled(SavedHost.label(nickname) == nil && !nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: { host in
                Text("Clear the name to use \(host.name).")
            }
            .refreshable { refreshHosts() }
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settings = true } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                }
                #endif
                ToolbarItem(placement: .automatic) {
                    Button(action: refreshHosts) {
                        Label("Refresh host list", systemImage: "arrow.clockwise")
                    }
                    .help("Refresh host list")
                }
            }
        }
        #if os(iOS)
        .onAppear {
            isSelecting = false
            if PairingRequest.take() { pairing = true }
            HostShortcutRoute.sessions.remove(browser)
            updateShortcut(scenePhase)
        }
        .sheet(isPresented: $pairing) { MacPairingView() }
        .sheet(isPresented: $showManualConnect) { ManualHostForm(select: select) }
        .sheet(isPresented: $settings) { ViewerSettings() }
        .fullScreenCover(isPresented: $practicing) { GesturePractice() }
        .onChange(of: pickerPresented) { _, _ in updateShortcut(scenePhase) }
        .onChange(of: scenePhase) { _, phase in updateShortcut(phase) }
        .onDisappear { removePicker() }
        .onChange(of: saved.hosts, initial: true) { _, _ in
            SavedHostShortcuts.updateAppShortcutParameters()
        }
        #endif
    }
}

#if os(iOS)
import AppIntents
import UIKit

// Only a visible, active picker can initiate a connection. Never leave a
// pending host for the picker that appears after a disconnect.
@MainActor
private enum HostShortcutRoute {
    static var pickers: [UUID: (SavedHost) -> Void] = [:]
    // ContentView owns one browser per window across picker/stream transitions.
    static let sessions = NSHashTable<ServiceBrowser>.weakObjects()
}

struct SavedHostEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Saved Host"
    static let defaultQuery = SavedHostQuery()

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(id)")
    }
}

struct SavedHostQuery: EntityStringQuery {
    @MainActor
    func suggestedEntities() async throws -> [SavedHostEntity] {
        // Keep hostnames out of system suggestions when app lock is on.
        guard !UserDefaults.standard.bool(forKey: ViewerPrivacy.key) else { return [] }
        return SavedHostsStore.shared.hosts.map {
            SavedHostEntity(id: $0.id, name: $0.displayName)
        }
    }

    func entities(for identifiers: [String]) async throws -> [SavedHostEntity] {
        let hosts = try await suggestedEntities()
        return identifiers.compactMap { id in hosts.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [SavedHostEntity] {
        try await suggestedEntities().filter {
            $0.name.localizedStandardContains(string) || $0.id.localizedStandardContains(string)
        }
    }
}

struct OpenSavedHostIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Saved Host"
    static let openAppWhenRun = true
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Host")
    var host: SavedHostEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$host)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Foreground launch can deliver the intent before SwiftUI activates.
        for _ in 0..<40 {
            try Task.checkCancellation()
            if HostShortcutRoute.sessions.anyObject != nil {
                return .result(dialog: "Disconnect the current session before opening another host.")
            }
            if UIApplication.shared.applicationState == .active,
               HostShortcutRoute.pickers.count == 1,
               let select = HostShortcutRoute.pickers.values.first {
                guard let saved = SavedHostsStore.shared.hosts.first(where: { $0.id == host.id }) else {
                    return .result(dialog: "This host is no longer saved.")
                }
                select(saved)
                return .result(dialog: "Opening \(host.name).")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return .result(dialog: "Open the host list in one window and try again.")
    }
}

struct SavedHostShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenSavedHostIntent(),
            phrases: [
                "Open \(\.$host) in \(.applicationName)",
                "Connect to \(\.$host) with \(.applicationName)",
                "Open a saved host in \(.applicationName)"
            ],
            shortTitle: "Open Saved Host",
            systemImageName: "desktopcomputer"
        )
    }
}
#endif

// MARK: - Glass button style

/// Button style matching the web viewer's liquid glass design.
/// Scales down on press with a spring animation.
struct GlassButtonStyle: ButtonStyle {
    var isActive: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .frame(minWidth: 38, minHeight: 36)
            .background(
                isActive
                    ? AnyShapeStyle(Color.accentColor.opacity(0.85))
                    : AnyShapeStyle(.ultraThinMaterial)
            )
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(.white.opacity(isActive ? 0.3 : 0.12), lineWidth: 0.5)
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
#if canImport(UIKit)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
#endif
    }
}

/// Video stream view — connects to the host, decodes HEVC, renders
/// decoded frames via Metal, and captures input.
/// Redraws only `content` when the numbers of a live picture change.
private struct MeterReading<Content: View>: View {
    @ObservedObject var meter: StreamMeter
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// The gear menu, isolated from StreamView's per-tick re-renders. StreamView
/// observes the session (stats ~2 Hz, rtt, thumbnails); rebuilding the Menu
/// with a fresh closure each time made its open list flicker and drop taps.
/// Holding the session unobserved and comparing by identity means only the
/// menu's own @AppStorage changes redraw it.
private struct StreamSettingsMenu: View, Equatable {
    let session: StreamSession
    @Binding var practicing: Bool
    #if os(iOS)
    let priority: StreamPriorityControl
    #endif

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.session === rhs.session }

    var body: some View {
        #if os(iOS)
        var settings = settings
        settings.priority = priority
        return settings
        #else
        settings
        #endif
    }

    private var settings: StreamSettingsView {
        StreamSettingsView(onPracticeChange: { practicing = $0 }) { fps, bitrateKbps, maxDimension in
            session.sendControl(.setStreamSettings(
                fps: fps,
                bitrateKbps: bitrateKbps,
                maxDimension: maxDimension
            ))
            #if canImport(UIKit)
            // Also reach the external-monitor session (the iPad's own is
            // paused in Trackpad mode). Read through `.shared` at call
            // time so this view still doesn't observe the controller.
            priority.settingsEdited()
            ExternalDisplayController.shared.temporarySettings = nil
            ExternalDisplayController.shared.applyStreamSettings(
                fps: fps,
                bitrateKbps: bitrateKbps,
                maxDimension: maxDimension
            )
            #endif
        }
    }
}

/// Shown whenever the picture is not. One headline keeps its place in the
/// layout through every state, so VoiceOver focus survives a retry.
private struct ConnectionFeedback: View {
    @ObservedObject var session: StreamSession
    let name: String
    /// Changes when VoiceOver should land on the headline.
    var focusRequest = 0
    /// What VoiceOver was last sent here to read.
    var announced: ConnectionAnnouncer.Message?
    let close: () -> Void
    var verifyAgain: () -> Void = {}
    /// What happened at each of this Mac's addresses.
    var routes: AnyView?
    @State private var waiting = false
    @AccessibilityFocusState private var headlineFocused: Bool

    private var phase: ConnectionAnnouncer.Phase { ConnectionAnnouncer.Snapshot(session).phase }

    private var headline: String {
        switch phase {
        case .idle: String(localized: "Disconnected")
        case .connecting:
            session.retryAttempt == 0 ? String(localized: "Connecting to \(name)")
                : String(localized: "Reconnecting to \(name)")
        case .checking: String(localized: "Checking this is your Mac…")
        case .unverified: String(localized: "Couldn’t verify this Mac.")
        case .waiting, .picture, .viewOnly: String(localized: "Waiting for stream")
        case .retrying, .failed: name
        case .wrongMac: String(localized: "This isn’t your paired Mac.")
        }
    }

    /// The same words the announcer would use, because moving focus here
    /// replaces speaking them.
    private var spokenHeadline: String {
        switch (phase, announced) {
        case (.retrying, .unreachable), (.connecting, .unreachable): ConnectionAnnouncer.Message.unreachable.text(name)
        case (.retrying, _), (.connecting, .lost): ConnectionAnnouncer.Message.lost.text(name)
        case (.failed, _): ConnectionAnnouncer.Message.failed.text(name)
        default: headline
        }
    }

    private var detail: String? {
        switch phase {
        case .idle, .connecting: return nil
        case .checking: return name
        case .waiting, .picture, .viewOnly:
            guard let label = session.identity.label else { return name }
            return "\(name)\n\(label)"
        case .unverified:
            if case .unreachable(let obstacle) = session.identity.phase { return obstacle.advice }
            return nil
        case .wrongMac: return String(localized: "No input or clipboard was sent.")
        case .retrying, .failed:
            if case .failed(let message) = session.state { return message }
            return nil
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            switch phase {
            case .connecting, .checking, .waiting, .picture, .viewOnly:
                ProgressView().controlSize(.regular).accessibilityHidden(true)
            case .unverified, .wrongMac:
                Image(systemName: "exclamationmark.shield").font(.title).accessibilityHidden(true)
            case .retrying, .failed:
                Image(systemName: "wifi.exclamationmark").font(.title).accessibilityHidden(true)
            case .idle: EmptyView()
            }
            Text(headline).font(.headline)
                .accessibilityLabel(spokenHeadline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headlineFocused)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
#if os(iOS)
            if explainsFailure { SupportReportPrompt() }
#endif
            if phase == .retrying { routes }
            if let date = session.retryDate {
                TimelineView(.periodic(from: .now, by: 1)) { value in
                    let seconds = max(0, Int(ceil(date.timeIntervalSince(value.date))))
                    Text("Retry \(session.retryAttempt) in \(seconds)s")
                        .monospacedDigit().font(.caption)
                        .accessibilityLabel("Next attempt soon")
                }
            }
            buttons
        }
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .keepsClear()
        .padding()
        .environment(\.colorScheme, .dark)
        .task(id: phase) {
            waiting = false
            guard phase == .waiting else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            waiting = true
        }
        // A change only. Appearing again must not repeat an old request.
        .onChange(of: focusRequest) { _, _ in
            headlineFocused = false
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                headlineFocused = true
            }
        }
    }

#if os(iOS)
    /// Also during the next attempt. The first pauses are too short to read
    /// the reason, and a Mac that doesn't answer takes 15 s each time.
    private var explainsFailure: Bool {
        if case .failed = session.state { return true }
        return session.state == .connecting && session.retryAttempt > 0
    }
#endif

    @ViewBuilder private var buttons: some View {
        switch phase {
        case .idle: Button("Back to hosts", action: close).buttonStyle(.bordered)
        case .connecting: Button("Cancel", action: close).buttonStyle(.bordered)
        case .unverified:
            VStack {
                SideBySide {
                    Button("Close", action: close).buttonStyle(.bordered)
                    Button("Try again", action: verifyAgain).buttonStyle(.borderedProminent)
                }
                Button("View without verifying") { session.viewWithoutVerifying() }
                    .buttonStyle(.borderless)
            }
        default:
            SideBySide {
                Button("Close", action: close).buttonStyle(.bordered)
                if session.canRetry && phase != .checking && (phase != .waiting || waiting) {
                    Button("Retry now") { session.retryNow() }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
}

/// Buttons in a row, or above each other when a large text size would break their words.
private struct SideBySide<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { content.fixedSize() }
            VStack { content }
        }
    }
}

extension HostIdentity {
    /// What the interface may claim. Nil while nothing is known yet.
    var label: String? {
        switch phase {
        case .verified: String(localized: "Verified Mac")
        case .checking: nil
        case .unpaired where fingerprint == nil: nil // Not connected yet.
        case .unpaired, .mismatch, .unreachable: String(localized: "Not verified. Use a trusted network.")
        }
    }

    var symbol: String {
        switch phase {
        case .verified: "checkmark.shield.fill"
        case .unpaired, .checking: "shield.slash"
        case .mismatch, .unreachable: "exclamationmark.shield"
        }
    }
}

extension HostIdentity.Obstacle {
    var advice: String {
        switch self {
        case .link: String(localized: "Check that pairing is enabled on the Mac and that TCP port 9003 is reachable. If the Mac revoked access, pair again.")
        case .busy: String(localized: "Another viewer is using this Mac’s companion. Disconnect it before trying again.")
        case .pairingMissing: String(localized: "The pairing key is missing from this device. Pair this Mac again.")
        case .certificate: String(localized: "The viewer couldn’t identify the active video stream. Reconnect to the Mac.")
        }
    }
}

@MainActor
enum VoiceOver {
    static func say(_ text: String, urgent: Bool = false) {
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = urgent ? .high : .default
        AccessibilityNotification.Announcement(message).post()
    }
}

extension ConnectionAnnouncer.Snapshot {
    @MainActor
    init(_ session: StreamSession) {
        self.init(phase: .idle, attempt: session.retryAttempt)
        switch session.state {
        case .disconnected: phase = .idle
        case .connecting: phase = .connecting
        case .failed:
            if session.identity.phase == .mismatch { phase = .wrongMac }
            else { phase = session.retryAttempt > 0 ? .retrying : .failed }
        case .connected:
            switch session.identity.phase {
            case .checking: phase = .checking
            case .unreachable where !session.identity.viewOnly: phase = .unverified
            case .unreachable: phase = session.pictureReady ? .viewOnly : .waiting
            default: phase = session.pictureReady ? .picture : .waiting
            }
        }
    }
}

struct StreamView: View {
    let host: FluxHost
    var onDisconnect: (() -> Void)?
    @StateObject private var session = StreamSession()
    @StateObject private var inputManager = InputManager()
    @StateObject private var clipboardManager = ClipboardManager()
    @State private var controlRepeater = ControlMessageRepeater()
#if canImport(UIKit)
    @State private var inputLease = InputLeaseSender()
#endif

    /// Currently selected display ID (nil = Unified / host decides).
    @State private var selectedDisplayID: UInt32? = nil
    /// One-shot per connection: re-apply the remembered display (or the
    /// first one) once the host reports its list. Every new connection
    /// starts on the host's default display, so this re-arms on each
    /// reconnect.
    @State private var didAutoSelectDisplay = false

#if canImport(UIKit)
    /// Only the cursor overlay observes per-move position changes.
    @State private var cursor = StreamCursorState()
    @State private var inputSurfaces = NSHashTable<InputCaptureView>.weakObjects()
    @State private var assist = InputAssist()

    private func cancelInput() {
        for surface in inputSurfaces.allObjects { surface.cancelInput() }
        // An armed right-click or an open nudge pad must not outlive the reason.
        assist.interrupt()
    }
#endif

    /// Soft keyboard visibility toggle (iOS only).
    @State private var showKeyboard = false
    @State private var practicing = false

    @State private var announcer = ConnectionAnnouncer()
    @State private var cardFocus = 0
    @State private var cardMessage: ConnectionAnnouncer.Message?
    /// Where VoiceOver goes once the card has made way for the picture.
    @AccessibilityFocusState private var controlsFocused: Bool

    private struct SpokenState: Equatable {
        let snapshot: ConnectionAnnouncer.Snapshot
        let visible: Bool
    }

    private var spokenState: SpokenState {
#if canImport(UIKit)
        let visible = viewerPhase != .background
#else
        let visible = true
#endif
        var snapshot = ConnectionAnnouncer.Snapshot(pillSession)
        snapshot.held = holdShows
        return SpokenState(snapshot: snapshot, visible: visible)
    }

    /// Restarted by every change, so only a state that lasts gets spoken.
    private func announce(_ state: SpokenState) async {
        guard state.visible else { announcer.resume(); return }
        announcer.observe(state.snapshot, at: ProcessInfo.processInfo.systemUptime)
        do { try await Task.sleep(for: .seconds(ConnectionAnnouncer.settleTime)) } catch { return }
        guard let next = announcer.settle(at: ProcessInfo.processInfo.systemUptime) else { return }
        switch next.focus {
        case .card:
            cardMessage = next.message
            cardFocus += 1
        case .controls:
            controlsFocused = true
            VoiceOver.say(next.message.text(host.displayName), urgent: true)
        case nil: VoiceOver.say(next.message.text(host.displayName), urgent: next.urgent)
        }
    }

    /// The person chose to watch a Mac that couldn't be verified.
    private var viewOnly: Bool { session.identity.showsPicture && !session.identity.allowsInput }

#if canImport(UIKit)
    @State private var profile: ViewerProfile
    @State private var showControls = false
    @State private var showCompanion = false
    @State private var showCommands = false
    @StateObject private var companion = ViewerCompanion()
    @StateObject private var sharingEnd = SharingEnd()
    @StateObject private var menuSearch = ViewerMenuSearch()
    @StateObject private var selectionAdjuster = SelectionAdjuster()
    @StateObject private var nearbyControls = NearbyControlsPicker()
    @StateObject private var macFiles = MacFiles()
    @StateObject private var recall = ViewRecall()
    @StateObject private var priority = StreamPriorityControl()
    @StateObject private var power = ViewerPower()
    @StateObject private var routes = ViewerRoutes.live()
    @State private var showKeys = false
    @State private var compactChrome = false
    @AppStorage(ToolbarMode.key) private var toolbarMode = ToolbarMode.all
    @AppStorage(ToolbarMode.hintKey) private var hintShown = false
    @State private var pictureSize: CGSize = .zero
    @StateObject private var guide = DisplayGuide()
    /// Someone picked another display and its first picture is still due.
    @State private var choosingDisplay = false
    @State private var displayArea: CGSize = .zero
    private var topInset: CGFloat {
        toolbarMode.inset(compactWidth: hSizeClass == .compact, collapsed: compactChrome)
    }
    private var trackpadMode: Bool { profile.trackpad }

    /// Without input a trackpad would be a dead surface.
    private var workspaceProfile: Binding<ViewerProfile> {
        guard viewOnly || companion.viewOnly else { return $profile }
        var watching = profile
        watching.dedicatedPad = false
        watching.oneHand = OneHandPreferences()
        return .constant(watching)
    }

    private var adaptiveRequest: AdaptiveRequest? {
        guard !monitorAttached else { return nil }
        return AdaptiveRequest(size: displayArea, longEdge: profile.displaySize,
                               followsViewport: profile.followViewport)
    }

    private struct ResizeInput: Equatable {
        let request: AdaptiveRequest?
        let automatic: Bool
        let ready: Bool
    }

    private var focusScene: DisplayHint.Scene {
        DisplayHint.Scene(viewing: selectedDisplayID, focused: companion.focusedDisplay,
                          displays: session.availableDisplays.map(\.id),
                          enabled: profile.pointToDialogs && companion.reportsFocusedDisplay && !monitorAttached
                              && heldSession == nil)
    }

    private var startConditions: WorkspaceStart.Conditions {
        let status = companion.status
        let showing = status.displayID != nil && status.displayID == selectedDisplayID && session.videoReady
        let refused = companion.ready && !companion.resizing && status.displayID == nil
        return WorkspaceStart.Conditions(
            streaming: session.state == .connected, ready: companion.ready, supported: status.supportsDisplay,
            present: status.displayID != nil, monitorAttached: monitorAttached, request: adaptiveRequest,
            settled: showing || refused)
    }

    private var currentSpot: ViewerSpot? {
        selectedDisplayID.map {
            ViewerSpot(display: $0, scale: viewportScale, offset: viewportOffset,
                       canvas: session.canvasSize, bounds: pictureSize)
        }
    }

    private func followHint() {
        guard let spot = currentSpot, let target = guide.follow(from: spot) else { return }
        selectDisplay(target, remember: false)
    }

    private func goBack() {
        guard let spot = guide.goBack() else {
            companion.show(String(localized: "That display is no longer connected."))
            return
        }
        selectDisplay(spot.display, remember: false)
    }

    /// Selecting a display fits it, so put the earlier view back once that
    /// display's own picture is here. A new shape allows only a close match.
    private func restoreSpot() {
        guard let spot = guide.hint.returning, spot.display == selectedDisplayID, session.videoReady else { return }
        viewportScale = spot.scale
        viewportOffset = spot.canvas == session.canvasSize && spot.bounds == pictureSize
            ? spot.offset : minimapOffset(for: spot.offset, scale: spot.scale)
        guide.arrived()
    }

    private var presentingControls: Bool {
        practicing || showControls || showCompanion || showCommands || showPasteModal || macFiles.fetching ||
            showDisplaySidebar || showDisplayArrangement || recall.presenting || external.room.showsSheet
    }

    private func connectCompanion() {
        companion.macName = host.name
        companion.attach(address: session.remoteHostIP, fingerprint: session.connectedPeerFingerprint)
    }

    /// The Mac refuses input either way. This keeps the viewer honest about it.
    private func applyViewOnly(_ blocked: Bool) {
        if blocked {
            cancelAttachmentSend()
            cancelInput()
            showKeys = false
            showKeyboard = false
            showCommands = false
            // An open draft stays. Sending it is refused, with the reason.
        }
        session.hostBlocksInput = blocked
        // Losing the companion link says nothing about the Mac's setting.
        if blocked || companion.ready { ViewOnlyBanner.announce(blocked) }
    }

    /// The Mac cut this device's companion off itself. Its pointer and keyboard
    /// stop here, because the engine takes them from every viewer.
    private func applyMoved(_ away: Bool) {
        if away {
            releaseInput()
            showKeys = false
            showKeyboard = false
            showCommands = false
        }
        session.movedAway = away
    }

    private func openHandedOver(_ view: HandoffView) {
        guard session.availableDisplays.contains(where: { $0.id == view.display }) else {
            companion.show(String(localized: "The view couldn’t be kept."))
            return
        }
        // This iPad is a trackpad. The monitor shows the whole display.
        if monitorDrivesInput { external.selectMonitorDisplay(view.display); return }
        handedOver = view
        if selectedDisplayID == view.display { placeHandedOver() } else { selectDisplay(view.display, remember: false) }
    }

    private func placeHandedOver() {
        guard let view = handedOver, view.display == selectedDisplayID, session.videoReady else { return }
        handedOver = nil
        let place = view.placement(fitted: fittedSize(scale: 1), picture: pictureSize)
        viewportScale = place.scale
        viewportOffset = minimapOffset(for: place.offset, scale: place.scale)
    }

    @discardableResult
    private func selectAdaptiveDisplay(_ displays: [DisplayInfo]) -> Bool {
        guard !monitorAttached, let id = companion.status.displayID,
              displays.contains(where: { $0.id == id }) else { return false }
        if !didAutoSelectDisplay || selectedDisplayID != id {
            didAutoSelectDisplay = true
            selectDisplay(id, remember: false)
        }
        return true
    }
#endif

    init(host: FluxHost, onDisconnect: (() -> Void)? = nil) {
        self.host = host
        self.onDisconnect = onDisconnect
#if canImport(UIKit)
        _profile = State(initialValue: ViewerProfile.load(ViewerProfile.key(for: host)))
#endif
    }

    /// Paste modal visibility.
    @State private var showPasteModal = false

    /// Media-paste (image/file) staging tray + flow state.
#if canImport(UIKit)
    @State private var watchSessionID = UUID()
    @AppStorage("watch.controls") private var watchEnabled = false
    @State private var watchPreviewEnabled = false
    @Environment(\.scenePhase) private var viewerPhase
    @State private var draftText = ""
    @State private var draftResumed = false
    @StateObject private var dictation = DictationHistory.shared()
    @StateObject private var reviewed = ViewerReviewedInput()
    @StateObject private var macLayout = ViewerKeyboardLayout()
    @StateObject private var clipboardUndo = ViewerClipboardUndo()
    @StateObject private var handoff = ViewerHandoff(name: UIDevice.current.name)
    /// The view another device handed over, until its display's picture is here.
    @State private var handedOver: HandoffView?
    @State private var transferFailed = false
    @State private var transferID: UUID?
    @State private var pendingPasteItems: [PastePreviewItem] = []
#endif
    @State private var showPasteTooLarge = false
    @State private var showPasteCellularConfirm = false

    /// Viewport zoom/pan state.
    @State private var viewportScale: CGFloat = 1.0
    @State private var viewportOffset: CGPoint = .zero

    /// Minimap visibility.
    @State private var showMinimap = false

    /// Display sidebar visibility.
    @State private var showDisplaySidebar = false

    /// External monitor arrangement editor visibility.
    @State private var showDisplayArrangement = false

#if canImport(UIKit)
    /// Drives the compact (iPhone) control-bar layout. `.compact` on
    /// iPhone portrait (and iPad Slide Over); `.regular` on iPad/Mac.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// External monitor coordinator (second stream + input routing).
    @ObservedObject private var external = ExternalDisplayController.shared
#endif

    /// Refresh sidebar thumbnails every 3 s while it's open (the host
    /// rate-limits sweeps to one per 2 s).
    private let thumbnailRefreshTimer =
        Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    private var rememberedNameKey: String { "stream.lastDisplayName.\(host.name)" }

    /// Last display picked on this host, persisted across launches:
    /// nil = never picked, .some(nil) = "All Displays", .some(id).
    private var rememberedDisplay: UInt32?? {
        get {
            let key = "stream.lastDisplay.\(host.name)"
            guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
            let raw = UserDefaults.standard.integer(forKey: key)
            return .some(raw == 0 ? nil : UInt32(raw))
        }
        nonmutating set {
            let key = "stream.lastDisplay.\(host.name)"
            switch newValue {
            case .none: UserDefaults.standard.removeObject(forKey: key)
            case .some(let id): UserDefaults.standard.set(Int(id ?? 0), forKey: key)
            }
        }
    }

    var body: some View {
#if canImport(UIKit)
        streamingView
            .sheet(isPresented: $showCompanion) {
                CompanionSettings(companion: companion, profile: $profile, name: host.displayName,
                                  displays: session.availableDisplays, request: adaptiveRequest,
                                  monitorAttached: monitorAttached, identity: session.identity,
                                  checksDevices: session.hostProvedPairing, sharingEndsAt: sharingEnd.endsAt,
                                  power: power,
                                  check: RemoteCheckSource(session: session, mac: host.name,
                                                           displayID: selectedDisplayID ?? (session.availableDisplays.count == 1
                                                               ? session.availableDisplays.first?.id : nil)),
                                  files: macFiles, metered: session.isExpensivePath, handoff: handoff, routes: routes)
            }
            .sheet(isPresented: $macFiles.fetching, onDismiss: macFiles.fetcher.close) {
                FileFetchView(fetcher: macFiles.fetcher, mac: host.displayName, metered: session.isExpensivePath,
                              again: macFiles.fetcher.askForSelection)
            }
            .modifier(RouteUpdates(routes: routes, session: session, companion: companion,
                                   showKeys: $showKeys, showKeyboard: $showKeyboard))
            .sharingEnd(sharingEnd, companion: companion, disconnect: session.disconnect)
            .powerNotice(power, companion: companion, session: session, sheet: $showCompanion)
            .modifier(FailureRecording(companion: companion, session: session))
            .streamPriorityTrial(priority, companion: companion, session: session, external: external)
            .onChange(of: viewerPhase) { _, phase in
                if phase != .active { watchPreviewEnabled = false }
                if phase == .background {
                    cancelAttachmentSend()
                    guide.cancelStart()
                    companion.stopMedia(because: .background)
                    companion.stop(keepingResume: true)
                    cancelInput()
                } else if phase == .active, session.state == .connected {
                    connectCompanion()
                }
            }
            .onChange(of: companion.status.displayID) { old, current in
                if current != nil {
                    selectAdaptiveDisplay(session.availableDisplays)
                } else if let old, old == selectedDisplayID {
                    didAutoSelectDisplay = false
                    restoreDisplay(session.availableDisplays.filter { $0.id != old })
                }
            }
            .onChange(of: companion.viewOnly) { _, blocked in applyViewOnly(blocked) }
            .onChange(of: handoff.movedTo != nil) { _, away in applyMoved(away) }
            .onChange(of: session.hostProvedPairing) { _, proved in
                // The proof can be what finds this Mac's key.
                if proved, companion.state == .unpaired, viewerPhase == .active { connectCompanion() }
            }
            .onChange(of: ResizeInput(request: adaptiveRequest, automatic: profile.resizesItself,
                                      ready: companion.ready)) { _, next in
                companion.viewportChanged(next.request, automatic: next.automatic)
            }
            .modifier(DisplayGuidance(guide: guide, companion: companion, scene: focusScene,
                                      conditions: startConditions))
            .modifier(ViewerMessages(
                companion: companion, sharingEnd: sharingEnd, clipboardUndo: clipboardUndo,
                scene: messageScene,
                topInset: compactChrome ? 56 : topInset + 8, input: inputSession) {
                VStack(spacing: 8) {
                    // Trackpad mode has its own row for the bar, where notices would cover it.
                    if !monitorDrivesInput { RoomHoldBar(controller: external) }
                    if messageScene.showsHandoff {
                        if messageScene.moved { HandoffMoved(handoff: handoff) }
                        else { HandoffPrompt(handoff: handoff) }
                    }
                    if !holdShows { deliveryBanner }
                    if !holdShows, monitorDrivesInput ? !external.room.state.engaged : session.videoReady {
                        DisplayNotices(guide: guide, companion: companion, displays: session.availableDisplays,
                                       companionReachable: companion.reachable,
                                       follow: followHint, goBack: goBack)
                    }
                }
            })
            .onChange(of: companion.status.textFocused) { _, focused in
                guard focused, profile.autoKeyboard, !showKeys, !presentingControls,
                      viewerPhase == .active, inputSession.acceptsNewInput else { return }
                showKeyboard = true
            }
            .onChange(of: showPasteModal) { _, open in
                if open { companion.stopMedia() }
                KeyClicks.shared.isMuted = open || companion.listening || companion.sharingMicrophone
            }
            .roomPreview(external)
#else
        streamingView
#endif
    }

#if canImport(UIKit)
    private var messageScene: BottomMessage.Scene {
        .init(held: holdShows, picture: pillSession.videoReady, composing: showPasteModal,
              companionOpen: showCompanion, viewOnly: companion.viewOnly, moved: handoff.movedTo != nil)
    }

    @ViewBuilder private var deliveryBanner: some View {
        if let item = reviewed.pending.item, item.state != .sending, !showPasteModal, pillSession.videoReady {
            DeliveryBanner(state: item.state, open: {
                draftText = item.text
                draftResumed = true
                showPasteModal = true
            }, discard: reviewed.discard)
        }
    }
#endif

    private var interactiveCanvas: some View {
        ZStack {
            Color(white: 0.08).ignoresSafeArea()

#if canImport(UIKit)
            if monitorDrivesInput {
                // Trackpad mode for an external monitor: no local video
                // (decode is paused), the surface drives the monitor.
                ExternalTrackpadSurface(
                    controller: external,
                    inputManager: inputManager,
                    profile: profile,
                    surfaces: inputSurfaces,
                    showKeyboard: showKeyboard && pillSession.videoReady && heldSession == nil,
                    holdBarInset: compactChrome ? (hSizeClass == .compact ? 60 : 8) : 0
                )
                .padding(.horizontal, 8)
                .padding(.top, topInset)
                .padding(.bottom, 8)
            } else {
                ViewerWorkspace(profile: workspaceProfile, showKeys: showKeys && !viewOnly,
                                systemKeyboard: showKeyboard && !viewOnly,
                                session: session, input: inputManager, surfaces: inputSurfaces, cursor: cursor,
                                macLayout: macLayout.active,
                                scale: $viewportScale, offset: $viewportOffset,
                                toolbarReserve: toolbarMode.reserve(compactWidth: hSizeClass == .compact,
                                                                    collapsed: compactChrome),
                                displayArea: $displayArea,
                                assist: assist, displayID: selectedDisplayID, companion: companion) {
                    videoStack.onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        pictureSize = size
                        viewportOffset = minimapOffset(for: viewportOffset, scale: viewportScale)
                    }
                }
                .padding(.horizontal, compactChrome ? 0 : 8)
                .padding(.top, topInset)
                .padding(.bottom, compactChrome ? 0 : 8)
            }
#else
            videoStack
                .padding(.horizontal, 8)
                .padding(.top, 52)
                .padding(.bottom, 8)
#endif
        }
        // Status bar + minimap as an overlay ON TOP of the ZStack,
        // so they receive touches above the UIView input capture.
        .overlay(alignment: .top) {
            controlBar
            .padding(.horizontal, 10)
            .padding(.top, 8)
            // No contentShape here: the HStack spans the full width
            // (Spacer), and a Rectangle shape would swallow taps in
            // the empty strip between controls — right where the Mac
            // menu bar renders. Buttons hit-test on their own.
            .onChange(of: session.availableDisplays, initial: true) { _, displays in
                restoreDisplay(displays)
            }
            // Observe transitions rather than resubscribing to a current-value
            // publisher on every redraw. Attaching the companion updates this view.
            .onChange(of: session.state, initial: true) { _, state in
                if state == .connected {
#if canImport(UIKit)
                    if viewerPhase == .active { connectCompanion() }
                    // A new host connection starts unpaused; re-apply
                    // the current visibility even if the mode is unchanged.
                    session.isDecodePaused = monitorDrivesInput
                    controlRepeater.send(.setVideoPaused(paused: monitorDrivesInput)) { [weak session] in
                        session?.sendControl($0)
                    }
#endif
                } else {
                    didAutoSelectDisplay = false
                    controlRepeater.cancelAll()
                    inputManager.cancelPendingControls()
#if canImport(UIKit)
                    cancelInput()
                    reviewed.streamLost()
                    if state == .disconnected { companion.stop() }
                    else { companion.pause() }
#endif
                    if !monitorDrivesInput {
#if canImport(UIKit)
                        if companion.status.displayID == nil {
                            showKeys = false
                            showKeyboard = false
                        }
#else
                        showKeyboard = false
#endif
                        showDisplaySidebar = false
                        showMinimap = false
                        session.thumbnailEnabled = false
                    }
                }
            }
        }
#if canImport(UIKit)
        .onChange(of: showMinimap) { _, visible in session.thumbnailEnabled = visible }
#endif
        .overlay(alignment: .leading) {
            if showDisplaySidebar {
                ZStack(alignment: .leading) {
                    // Scrim: pauses input to the Mac while picking a
                    // display; tap anywhere outside to dismiss.
                    Color.black.opacity(0.25)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { closeDisplaySidebar() }
                        .transition(.opacity)

                    DisplaySidebarView(
                        displays: session.availableDisplays,
                        thumbnails: session.displayThumbnails,
                        selectedDisplayID: selectedDisplayID,
                        onSelect: { displayID in
                            selectDisplay(displayID)
                            closeDisplaySidebar()
                        },
                        onClose: { closeDisplaySidebar() }
                    )
                    .padding(.leading, 10)
                    .padding(.vertical, 52)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
        }
    }

    private var streamControls: some View {
        interactiveCanvas
        .onReceive(thumbnailRefreshTimer) { _ in
            if showDisplaySidebar {
                session.sendControl(.requestDisplayThumbnails)
            }
        }
#if canImport(UIKit)
        .modifier(MacAccessPanels(controls: nearbyControls, selection: selectionAdjuster,
                                  displayID: selectedDisplayID, topInset: topInset,
                                  allowed: session.identity.allowsInput && !companion.viewOnly) { profile.trackpad = true })
        .sheet(isPresented: $showControls) {
            ViewerPreferences(hostName: host.displayName, profile: $profile,
                              watchPreviewEnabled: $watchPreviewEnabled, assist: assist, macLayout: macLayout,
                              battery: MacBattery.shared.store == nil ? nil : companion.canReportPower)
        }
        .onChange(of: presentingControls) { _, presenting in
            if presenting { cancelInput() }
        }
        .onChange(of: profile) { _, value in value.save(ViewerProfile.key(for: host)) }
        .onChange(of: profile.matchMacLayout, initial: true) { _, matches in macLayout.enabled = matches }
        .modifier(MacBatteryLink(companion: companion, mac: .init(address: session.remoteHostIP ?? "", name: host.name),
                                 wanted: profile.showBattery))
        .onChange(of: watchRegistration, initial: true) { _, _ in registerWatch() }
        .onChange(of: watchEnabled) { _, enabled in
            if !enabled { watchPreviewEnabled = false }
        }
        .onChange(of: pillSession.videoReady) { _, ready in
            if !ready {
                cancelAttachmentSend()
                cancelInput()
                companion.pictureStopped(streaming: pillSession.state == .connected, choosingDisplay: choosingDisplay)
            } else {
                choosingDisplay = false
                companion.pictureReturned()
                restoreSpot()
                placeHandedOver()
            }
        }
        .onChange(of: pillSession.state) { _, state in
            if state != .connected { watchPreviewEnabled = false }
        }
        .onChange(of: selectedDisplayID) { _, id in
            watchPreviewEnabled = false
            fitDisplay()
            external.iPadDisplayID = id
        }
        .onChange(of: monitorAttached) { _, attached in
            // Its button is gone while a monitor is attached.
            if attached { closeDisplaySidebar() }
        }
        .onChange(of: monitorDrivesInput) { _, toMonitor in
            cancelAttachmentSend()
            watchPreviewEnabled = false
            // Release any button still held on the session losing
            // input, and skip decoding the iPad's own (hidden) video
            // while it's a trackpad.
            cancelInput()
            let previous = toMonitor ? session : external.monitorSession
            previous.sendControl(.mouseButton(button: 0, pressed: false))
            previous.sendControl(.mouseButton(button: 1, pressed: false))
            session.isDecodePaused = toMonitor
            controlRepeater.send(.setVideoPaused(paused: toMonitor)) { [weak session] in
                session?.sendControl($0)
            }
            // Cancel pending key releases and bind retries to the new
            // destination rather than following a changing input route.
            let target = external.inputSession(primary: session)
            inputManager.route { [weak target] in target?.sendViewerInput($0) ?? false }
            if !toMonitor { external.monitorCursor = nil }
        }
#endif
    }

    private var streamLifecycle: some View {
        streamControls
        .onAppear {
#if canImport(UIKit)
            session.requiresIdentity = { [weak companion] in companion?.requiresIdentity($0) ?? true }
            companion.onIdentity = { [weak session] verdict, fingerprint in
                session?.identify(verdict, for: fingerprint)
            }
            companion.onForget = { [weak session] in session?.forgetIdentity() }
            companion.onRestart = { [weak session, weak external] limit in
                for shown in [session, external?.monitorSession].compactMap({ $0 }) {
                    if let limit { shown.expectRestart(within: limit) } else { shown.cancelExpectedRestart() }
                }
            }
#endif
            session.connect(endpoint: host.endpoint, hostName: host.name, penPort: host.penPort)

#if canImport(UIKit)
            companion.forgetCopies = { ViewerPairings.saved.forgetCopies(of: $0) }
            guide.begin = { [weak companion] in companion?.resizeNow($0, starting: true) }
            session.onViewerInput = { [weak guide] in if $0.isWork { guide?.cancelStart() } }
            if profile.startAdaptive { guide.arm() }

            // Wire the InputManager's send callback to whichever session
            // has input: the iPad's, or the external monitor's while the
            // iPad is its trackpad.
            attachExternalDisplay()
            session.isDecodePaused = monitorDrivesInput
            let target = external.inputSession(primary: session)
            inputManager.route { [weak target] in target?.sendViewerInput($0) ?? false }

            // Apple Pencil → dedicated pen flow (pressure + tilt at
            // 240 Hz, isolated from pixel traffic).
            inputManager.sendStylus = { [weak session, weak external] sample in
                guard let session else { return }
                (external?.inputSession(primary: session) ?? session).sendStylusSample(sample)
            }
#else
            // Wire the InputManager's send callback to the session.
            inputManager.sendControl = { [weak session] message in
                session?.sendViewerInput(message)
            }

            // Apple Pencil → dedicated pen flow (pressure + tilt at
            // 240 Hz, isolated from pixel traffic).
            inputManager.sendStylus = { [weak session] sample in
                session?.sendStylusSample(sample)
            }
#endif

            // Remember successfully connected hosts (by resolved IP —
            // stable on Tailscale) so they appear in the Saved section
            // with live reachability, where Bonjour can't browse.
            let hostName = host.name
            let penPort = host.penPort
            session.onResolvedEndpoint = { ip, pixelPort in
                SavedHostsStore.shared.add(
                    name: hostName,
                    host: ip,
                    pixelPort: pixelPort,
                    penPort: penPort
                )
            }

            // Also save the host's Tailscale address (from Welcome) so the
            // app can reconnect off-LAN (cellular) without manual entry —
            // the local IPs above don't route there. Same ports, since the
            // host binds 0.0.0.0.
            let pixelPort = host.pixelPort
#if canImport(UIKit)
            let suggest = { [weak routes] in routes?.suggest($0) }
#else
            let suggest: (String) -> Void = { _ in }
#endif
            let nickname = host.nickname
            session.onTailscaleAddress = { tsIP in
                suggest(tsIP)
                let store = SavedHostsStore.shared
                let known = store.hosts.first { $0.host == tsIP && $0.pixelPort == pixelPort }
                store.add(
                    name: hostName,
                    host: tsIP,
                    pixelPort: pixelPort,
                    penPort: penPort,
                    nickname: known?.nickname ?? nickname
                )
            }

            // Local clipboard changes → send to host.
            clipboardManager.onClipboardChanged = { [weak inputManager] text in
                inputManager?.syncClipboard(text)
            }

            // Incoming ClipboardSync from host → write to local clipboard.
#if canImport(UIKit)
            inputLease.start(held: { [weak session, weak external] in
                guard let session else { return InputLease() }
                let held = (external?.inputSession(primary: session) ?? session).heldInput
                return InputLease(buttons: held.buttons, keys: held.keys)
            }, send: { [weak companion] in companion?.send($0, to: InputLease.feature) ?? false })
            companion.acceptsInput = { [weak session, weak external] in
                guard let session else { return false }
                return (external?.inputSession(primary: session) ?? session).admitInput()
            }
            let preferences = $profile
            reviewed.use(companion)
            clipboardUndo.use(companion)
            handoff.use(companion)
            handoff.hasPicture = { [weak session, weak external] in
                guard let session else { return false }
                return external?.showsCurrentPicture(primary: session) ?? session.pictureCurrent
            }
            handoff.currentView = {
                guard let id = selectedDisplayID, session.videoReady else { return nil }
                return HandoffView(display: id, zoomed: fittedSize(scale: viewportScale), offset: viewportOffset,
                                   picture: pictureSize)
            }
            handoff.open = { openHandedOver($0) }
            macLayout.use(companion, input: inputManager)
            session.onPong = { [weak reviewed] _ in reviewed?.hostReplied() }
            macFiles.connect(companion, key: ViewerProfile.key(for: host))
            TakeDestination.shared.mac = .init(name: host.displayName, saver: macFiles.saver) { [weak session] in
                session?.isExpensivePath ?? true
            }
            menuSearch.connect(companion)
            selectionAdjuster.connect(companion)
            nearbyControls.connect(companion)
            routes.connect(to: session, companion: companion, port: host.pixelPort)
            companion.clipboard.receive = { [weak clipboardManager] text in
                guard UIApplication.shared.applicationState == .active,
                      preferences.wrappedValue.receiveClipboard,
                      let clipboardManager else { return false }
                clipboardManager.writeLocally(text)
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied from Mac."))
                return true
            }
            session.onClipboardSync = { [weak clipboardManager] text in
                guard UIApplication.shared.applicationState == .active,
                      preferences.wrappedValue.receiveClipboard,
                      CompanionClipboard.valid(text) else { return }
                clipboardManager?.writeLocally(text)
            }
#else
            session.onClipboardSync = { [weak clipboardManager] text in clipboardManager?.write(text) }
#endif
        }
        .onDisappear {
            controlRepeater.cancelAll()
#if canImport(UIKit)
            external.monitorSession.isComposing = false // It outlives this view.
            cancelAttachmentSend()
            cancelInput()
            guide.begin = nil
            handoff.release()
            routes.end()
            session.onViewerInput = nil
            companion.clipboard.receive = nil
            inputLease.stop()
            companion.stop()
            session.onPong = nil
            reviewed.sessionEnded()
            macFiles.disconnect(companion)
            // The next session may have appeared already.
            if TakeDestination.shared.mac?.saver === macFiles.saver { TakeDestination.shared.mac = nil }
            macLayout.ended()
            CompanionBridge.shared.removeSession(watchSessionID)
            external.detachPrimary(session)
            session.isDecodePaused = false
#endif
            inputManager.sendControl = nil
            inputManager.sendStylus = nil
            session.onResolvedEndpoint = nil
            session.onTailscaleAddress = nil
            clipboardManager.onClipboardChanged = nil
            session.onClipboardSync = nil
            session.disconnect()
        }
    }

    private var canTransfer: Bool {
        session.state == .connected && inputSession.acceptsNewInput
    }

    /// A sheet that sends to the Mac or the keyboard is open, or files are on
    /// their way. The keyboard has its own window, so its touches are not seen
    /// in time, and losing the first letter of a word is worse than losing a tap.
    private var composing: Bool {
#if canImport(UIKit)
        showKeyboard || showPasteModal || showCommands || transferID != nil
#else
        false
#endif
    }

    private var streamingView: some View {
        streamLifecycle
        // Show TrustPromptView whenever the TLS verify block produces a new
        // or changed certificate that requires user attention.
        .sheet(item: $session.trustPrompt) { prompt in
            TrustPromptView(prompt: prompt)
                .presentationDetents([.medium])
        }
        .sheet(isPresented: $showPasteModal) {
            pasteModalContent
                .presentationDetents([.large])
        }
#if canImport(UIKit)
        .sheet(isPresented: $showDisplayArrangement) {
            DisplayArrangementView(controller: external)
        }
        .modifier(ViewRecallPresenter(recall: recall, session: session, screen: .init(
            host: ViewerProfile.key(for: host), name: host.name,
            address: session.remoteHostIP ?? "", display: selectedDisplayID)))
        .alert("Transfer interrupted", isPresented: $transferFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your Mac before retrying. The attachment may have arrived.")
        }
        .alert("Too large to paste", isPresented: $showPasteTooLarge) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Keep the combined size of attachments below 50 MiB.")
        }
        .overlayPreferenceValue(ClearOfMessages.self) { clear in
            InFreeSpace(clear: clear) {
            VStack(spacing: 8) {
            FileSavePanel(saver: macFiles.saver, items: $pendingPasteItems, mac: host.displayName,
                          connected: canTransfer, metered: session.isExpensivePath)
                .keepsClear()
                .padding(.horizontal, 12)
                .padding(.bottom, pendingPasteItems.isEmpty ? 14 : 0)
            if !pendingPasteItems.isEmpty {
                PastePreviewTray(
                    items: $pendingPasteItems,
                    destination: host.displayName, connected: canTransfer,
                    onSend: { sendPendingPasteItems() },
                    onCancel: cancelAttachmentSend,
                    onRemove: { item in
                        pendingPasteItems.removeAll { $0.id == item.id }
                        macFiles.saver.remove(item: item.id)
                    }
                )
                .keepsClear()
                .confirmationDialog("Send over cellular?", isPresented: $showPasteCellularConfirm, titleVisibility: .visible) {
                    Button("Send anyway") { dispatchPendingPasteItems() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("You're on a metered connection — this may use significant data.")
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            }
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: pendingPasteItems.count)
#endif
        .allowsHitTesting(pillSession.pictureReady && heldSession == nil)
        .accessibilityHidden(!pillSession.pictureReady || heldSession != nil)
        .dropsClear(!pillSession.pictureReady || heldSession != nil)
        // The gate is shut by now. Then let go of what was held.
        .onChange(of: heldSession == nil) { _, free in
            if !free { releaseInput() }
        }
        .overlay {
            if pillSession.pictureReady, let held = heldSession {
                PictureHoldCard(session: held, onMonitor: held !== session && !roomHeld, close: disconnectViewer,
                                resume: resumeHeld)
                    .transition(.opacity)
            }
        }
#if !canImport(UIKit)
        .overlay(alignment: .bottom) {
            StaleInputHint(session: inputSession).id(ObjectIdentifier(inputSession))
        }
#else
        .background {
            TouchDownWatcher { [weak session, weak external] in
                guard let session else { return }
                (external?.inputSession(primary: session) ?? session).expectInput()
            }
        }
#endif
        .onChange(of: composing) { _, open in
            session.isComposing = open
#if canImport(UIKit)
            external.monitorSession.isComposing = open
#endif
        }
        .overlay {
            if !pillSession.pictureReady {
                ZStack {
                    Color(white: 0.08).ignoresSafeArea()
                    ConnectionFeedback(session: pillSession, name: host.displayName, focusRequest: cardFocus,
                                       announced: cardMessage, close: disconnectViewer, verifyAgain: verifyAgain,
                                       routes: routeReport)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if viewOnly && pillSession.pictureReady && heldSession == nil { viewOnlyNotice }
        }
        .task(id: spokenState) { await announce(spokenState) }
        // Opt out of SwiftUI keyboard avoidance: the soft keyboard
        // overlays the stream instead of squeezing the video into the
        // space above it.
        .ignoresSafeArea(.keyboard)
    }

    private var routeReport: AnyView? {
#if canImport(UIKit)
        AnyView(RouteReport(routes: routes, close: disconnectViewer))
#else
        nil
#endif
    }

    private func verifyAgain() {
        if session.identity.phase == .unreachable(.certificate) {
            session.retryNow()
            return
        }
#if canImport(UIKit)
        companion.verifyAgain()
#endif
    }

    private var viewOnlyNotice: some View {
        VStack(spacing: 8) {
            Text("View only. Input stays off until this Mac is verified.")
                .font(.callout.weight(.medium)).multilineTextAlignment(.center)
            Button("Try again", action: verifyAgain).buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .keepsTouches()
        .keepsClear()
        .padding()
        .environment(\.colorScheme, .dark)
    }

    /// The hold card covers the picture. It comes before every other overlay.
    private var holdShows: Bool { pillSession.pictureReady && heldSession != nil }

    /// The frozen session that stopped input: where input goes, or what is shown.
    private var heldSession: StreamSession? {
        [inputSession, pillSession].first { $0.inputHold != nil }
    }

    private func resumeHeld() {
        // Whatever was pressed over the frozen picture stays unsent.
        releaseInput()
        heldSession?.resumeInput()
    }

    /// Release buttons, keys, gestures, a pen stroke and drag lock, and drop
    /// work that would act on the Mac.
    private func releaseInput() {
#if canImport(UIKit)
        cancelAttachmentSend()
        cancelInput()
#endif
        inputManager.releaseHeld()
    }

    private func restoreDisplay(_ displays: [DisplayInfo]) {
#if canImport(UIKit)
        if !didAutoSelectDisplay && selectAdaptiveDisplay(displays) { return }
#endif
        // Restore the display the user last picked on this host;
        // otherwise default to the first display (zero-copy
        // single-display path) instead of the unified composite.
        guard !didAutoSelectDisplay, let first = displays.first else { return }
        didAutoSelectDisplay = true
        let target: UInt32?
        switch rememberedDisplay {
        case .some(.none):
            target = nil // "All Displays"
        case .some(.some(let id)) where displays.contains(where: { $0.id == id }):
            target = id
        case .some(.some):
            // IDs aren't stable for every display — a virtual
            // display gets a fresh one each time it's created —
            // so fall back to the remembered name.
            let name = UserDefaults.standard.string(forKey: rememberedNameKey)
            target = displays.first(where: { !$0.name.isEmpty && $0.name == name })?.id ?? first.id
        default:
            target = first.id
        }
        selectedDisplayID = target
        session.resetDecodePipeline()
        controlRepeater.send(.setActiveDisplay(displayId: target)) { [weak session] in
            session?.sendControl($0)
        }
    }

    /// Point the iPad's stream at a host display (nil = All Displays)
    /// and remember it for this host.
    private func selectDisplay(_ displayID: UInt32?, remember: Bool = true) {
#if canImport(UIKit)
        cancelInput()
        choosingDisplay = true
        if remember { guide.cancelStart() }
#endif
        selectedDisplayID = displayID
        var persistent = remember
#if canImport(UIKit)
        if let displayID, displayID == companion.status.displayID { persistent = false }
#endif
        if persistent {
            rememberedDisplay = .some(displayID)
            UserDefaults.standard.set(
                session.availableDisplays.first(where: { $0.id == displayID })?.name,
                forKey: rememberedNameKey
            )
        }
#if canImport(UIKit)
        // Set now, not via onChange, so the external display menu's
        // snapshot in this same render already marks it.
        external.iPadDisplayID = displayID
#endif
        session.resetDecodePipeline()
        controlRepeater.send(.setActiveDisplay(displayId: displayID)) { [weak session] in
            session?.sendControl($0)
        }
    }

    /// Video + input capture share the same padded frame so
    /// coordinate mapping is accurate.
    private var videoStack: some View {
        ZStack {
            MetalVideoView(session: session)
                .background {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.black)
                        .shadow(color: .black.opacity(0.5), radius: 16, y: 4)
                }
                .scaleEffect(viewportScale)
                .offset(x: viewportOffset.x, y: viewportOffset.y)

#if canImport(UIKit)
            InputCaptureViewRepresentable(
                inputManager: inputManager,
                canvasSize: session.canvasSize,
                profile: profile,
                surfaces: inputSurfaces,
                showKeyboard: showKeyboard && session.videoReady && heldSession == nil,
                trackpadMode: trackpadMode,
                trackpadGestures: session.trackpadGestures,
                viewportScale: viewportScale,
                viewportOffset: viewportOffset,
                trackpadLink: trackpadMode ? external.secondScreenLink : nil,
                onLinkedDisplayActive: { onMonitor in
                    // The cursor crossed between the iPad's display and
                    // the monitor's: input follows it.
                    external.setCursorOnMonitor(onMonitor)
                    let target = external.inputSession(primary: session)
                    inputManager.route { [weak target] in target?.sendViewerInput($0) ?? false }
                },
                onLinkedCursorMoved: { pt in
                    if let pt { external.monitorCursor = pt }
                },
                onPointerMoved: { pt in cursor.position = pt },
                onViewportChanged: { scale, offset in
                    if scale > 1.01 { guide.cancelStart() }
                    viewportScale = scale
                    viewportOffset = offset
                }
            )
            // Only the input surface: Show controls and Fit lie on top of it.
            .allowsHitTesting(!viewOnly)
#elseif canImport(AppKit)
            MacInputCaptureViewRepresentable(
                inputManager: inputManager,
                canvasSize: session.canvasSize
            )
#endif
#if canImport(UIKit)
            // Software cursor for trackpad/mouse
            StreamCursorOverlay(cursor: cursor)
                .allowsHitTesting(false)
#endif
        }
#if canImport(UIKit)
        .overlay {
            if showMinimap && !monitorDrivesInput {
                MinimapView(
                    meter: session.meter,
                    viewportScale: viewportScale,
                    viewportOffset: viewportOffset,
                    viewBounds: pictureSize,
                    canvasSize: session.canvasSize,
                    onPanNormalized: { nx, ny in
                        let zoomed = fittedSize(scale: viewportScale)
                        viewportOffset = minimapOffset(for: CGPoint(x: (0.5 - nx) * zoomed.width,
                                                                   y: (0.5 - ny) * zoomed.height),
                                                       scale: viewportScale)
                    },
                    onZoomChanged: { newScale in
                        // Preserve the visible center as we zoom, even
                        // when returning from a far corner of the map.
                        let ratio = newScale / viewportScale
                        let proposed = CGPoint(x: viewportOffset.x * ratio, y: viewportOffset.y * ratio)
                        viewportOffset = minimapOffset(for: proposed, scale: newScale)
                        viewportScale = newScale
                    },
                    isVisible: $showMinimap,
                    assist: assist,
                    recall: recall
                )
                .onAppear { assist.minimapOpen = true }
                .onDisappear { assist.minimapOpen = false }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: showMinimap)
        .overlay {
            NearbyControlsLayer(picker: nearbyControls,
                                viewport: TouchViewport(bounds: CGRect(origin: .zero, size: pictureSize),
                                                        canvas: session.canvasSize, zoom: viewportScale,
                                                        offset: viewportOffset),
                                displayID: selectedDisplayID)
        }
        .overlay(alignment: .bottomLeading) {
            if viewportScale > 1.01 && !showMinimap {
                Button(action: fitDisplay) {
                    Label("Fit", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(GlassButtonStyle())
                .accessibilityLabel("Fit entire display")
                .accessibilityValue(Text(viewportScale, format: .percent))
                .keepsClear()
                .padding(8)
            }
        }
        .overlay(alignment: showMinimap ? .topLeading : .bottomTrailing) {
            // Opposite the overview, which starts at the bottom right.
            if companion.offersResize(to: adaptiveRequest, monitorAttached: monitorAttached) {
                ResizeToFitButton(companion: companion, request: adaptiveRequest)
                    .font(.subheadline.weight(.medium))
                    .buttonStyle(GlassButtonStyle())
                    .keepsClear()
                    .padding(8)
                    .onAppear { assist.resizeOffered = true }
                    .onDisappear { assist.resizeOffered = false }
            }
        }
        .overlay(alignment: .topTrailing) {
            // In landscape the keys or pad can sit beside the picture.
            // Anchor the floating controls to the picture, not the window.
            if compactChrome {
                floatingControls
                    .padding(.top, 8)
                    .padding(.trailing, 10)
            }
        }
#endif
    }

#if canImport(UIKit)
    private struct WatchRegistration: Equatable {
        let connected: Bool
        let enabled: Bool
        let monitor: Bool
        let preview: Bool
    }

    private var watchRegistration: WatchRegistration {
        let available = viewerPhase == .active && !presentingControls && pendingPasteItems.isEmpty && session.trustPrompt == nil
        return WatchRegistration(connected: inputSession.acceptsNewInput && available,
                                 enabled: watchEnabled, monitor: monitorDrivesInput,
                                 preview: watchEnabled && watchPreviewEnabled)
    }

    private func registerWatch() {
        let registration = watchRegistration
        let target = pillSession
        var capture: (@MainActor () async -> Data?)?
        if registration.preview && registration.connected {
            capture = { [weak target] in
                guard UserDefaults.standard.bool(forKey: "watch.controls") else { return nil }
                return await target?.nextFrameJPEG(maxBytes: WatchLookReply.maxBytes)
            }
        }
        CompanionBridge.shared.setSession(watchSessionID, connected: registration.connected,
            allowed: registration.enabled ? Set(WatchAction.allCases) : [],
            preview: capture) { [weak session, weak external, weak inputManager] action in
            // Ask the session that gets the input now, which may have changed.
            guard let inputManager, let session,
                  (external?.inputSession(primary: session) ?? session).admitInput(),
                  UserDefaults.standard.bool(forKey: "watch.controls") else { return false }
            switch action {
            case .previousSlide: inputManager.tapHostAction("ArrowLeft")
            case .nextSlide: inputManager.tapHostAction("ArrowRight")
            case .missionControl: inputManager.tapHostAction("MissionControl")
            }
            return true
        }
    }

    private func fittedSize(scale: CGFloat) -> CGSize {
        TouchViewport(bounds: CGRect(origin: .zero, size: pictureSize), canvas: session.canvasSize,
                      zoom: scale, offset: .zero).frame.size
    }

    private func minimapOffset(for value: CGPoint, scale: CGFloat) -> CGPoint {
        let zoomed = fittedSize(scale: scale)
        let x = max(0, (zoomed.width - pictureSize.width) / 2)
        let y = max(0, (zoomed.height - pictureSize.height) / 2)
        return CGPoint(x: min(x, max(-x, value.x)), y: min(y, max(-y, value.y)))
    }

    private func fitDisplay() {
        viewportScale = 1
        viewportOffset = .zero
    }

    /// The iPad is a trackpad for the external monitor right now.
    private var monitorDrivesInput: Bool { external.inputTargetsMonitor }

    /// An external monitor is attached (its menu is in the control bar).
    private var monitorAttached: Bool { external.isMonitorConnected }
    /// The monitor keeps an older picture. The current one is on the iPad.
    private var roomHeld: Bool { external.room.state.engaged }

    /// Session whose stats the status pill shows.
    private var pillSession: StreamSession {
        monitorDrivesInput ? external.monitorSession : session
    }

    /// Session that receives input. Not `pillSession` once the cursor crossed
    /// onto the monitor in Second screen mode.
    private var inputSession: StreamSession { external.inputSession(primary: session) }

    /// Hand the iPad session to the external-monitor coordinator.
    private func attachExternalDisplay() {
        external.iPadDisplayID = selectedDisplayID
        external.attachPrimary(session, hostName: host.name, endpoint: host.endpoint, penPort: host.penPort)
    }
#else
    private var monitorDrivesInput: Bool { false }
    private var monitorAttached: Bool { false }
    private var roomHeld: Bool { false }
    private var pillSession: StreamSession { session }
    private var inputSession: StreamSession { session }
#endif

#if canImport(UIKit)
    /// Inspect the iPad clipboard and STAGE it in the preview tray:
    /// images and files become removable chips ready to send to the Mac;
    /// plain text falls back to the type/paste modal.
    private func handlePasteToHost() {
        let pb = UIPasteboard.general

        // 1. Image (screenshot, copied photo, image from the web).
        if pb.hasImages, let image = pb.image, let png = image.pngData() {
            stagePaste(
                ClipboardBlobData(kind: .image, uti: "public.png", filename: "", data: png),
                thumbnail: image, name: "Image", badge: "PNG"
            )
            return
        }

        // 2. A file / arbitrary data item (Files app, documents, video).
        if !pb.hasStrings, let (data, uti, name) = firstFileItem(pb) {
            let badge = (UTType(uti)?.preferredFilenameExtension ?? "file").uppercased()
            stagePaste(
                ClipboardBlobData(kind: .file, uti: uti, filename: name, data: data),
                thumbnail: UIImage(data: data), name: name, badge: badge
            )
            return
        }

        // 3. Show the pasted text for review before sending.
        draftText = pb.string ?? ""
        draftResumed = false
        showPasteModal = true
    }

    /// Pick the richest non-text data representation off the first
    /// pasteboard item.
    private func firstFileItem(_ pb: UIPasteboard) -> (Data, String, String)? {
        guard let item = pb.items.first else { return nil }
        let textTypes: Set<String> = [
            "public.utf8-plain-text", "public.text", "public.plain-text", "public.url",
        ]
        for (uti, value) in item {
            guard !textTypes.contains(uti), let data = value as? Data, !data.isEmpty else { continue }
            let ext = UTType(uti)?.preferredFilenameExtension ?? "bin"
            return (data, uti, "pasted.\(ext)")
        }
        return nil
    }

    /// Add an item to the staging tray (or reject if over the size cap).
    private func stagePaste(_ blob: ClipboardBlobData, thumbnail: UIImage?, name: String, badge: String) {
        stageAttachment(PastePreviewItem(blob: blob, thumbnail: thumbnail, displayName: name, typeBadge: badge))
    }

    private func stageAttachment(_ item: PastePreviewItem) {
        let staged = pendingPasteItems.reduce(0) { $0 + $1.blob.data.count }
        guard item.blob.data.count + staged <= ClipboardBlobData.maxBytes else {
            showPasteTooLarge = true
            return
        }
        pendingPasteItems.append(item)
    }

    /// Send the whole tray, with a one-time cellular confirmation.
    private func sendPendingPasteItems() {
        guard !pendingPasteItems.isEmpty else { return }
        if session.isExpensivePath {
            showPasteCellularConfirm = true
            return
        }
        dispatchPendingPasteItems()
    }

    private func dispatchPendingPasteItems() {
        guard canTransfer, viewerPhase == .active, !pendingPasteItems.isEmpty, transferID == nil else { return }
        let id = UUID()
        transferID = id
        for index in pendingPasteItems.indices { pendingPasteItems[index].isSending = true }
        sendNextAttachment(id)
    }

    private func cancelAttachmentSend() {
        guard transferID != nil else { return }
        transferID = nil
        for index in pendingPasteItems.indices { pendingPasteItems[index].isSending = false }
        session.cancelClipboardTransfer()
    }

    /// Keep the Mac pasteboard from being overwritten by concurrent transfers.
    private func sendNextAttachment(_ id: UUID) {
        guard transferID == id else { return }
        guard viewerPhase == .active, canTransfer, inputSession.admitInput(),
              let index = pendingPasteItems.firstIndex(where: \.isSending) else {
            cancelAttachmentSend()
            return
        }
        pendingPasteItems[index].attempted = true
        let item = pendingPasteItems[index]
        session.sendClipboardBlob(item.blob) { success in
            guard transferID == id else { return }
            if success {
                pendingPasteItems.removeAll { $0.id == item.id }
                if pendingPasteItems.contains(where: \.isSending) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sendNextAttachment(id) }
                } else {
                    transferID = nil
                }
            } else {
                cancelAttachmentSend()
                transferFailed = true
            }
        }
    }
#endif

    private func closeDisplaySidebar() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            showDisplaySidebar = false
        }
    }

    @ViewBuilder
    private var pasteModalContent: some View {
#if canImport(UIKit)
        PasteModalView(destination: host.displayName, initialText: draftText,
                       connected: canTransfer, session: inputSession, resume: resumeHeld,
                       resumed: draftResumed, history: dictation,
                       companion: companion, reviewed: reviewed, typing: profile) { text in
            inputSession.sendViewerInput(.textInput(text: text))
        }
#else
        EmptyView()
#endif
    }

    /// Top control bar. On regular width (iPad / Mac) it's a single row
    /// with the host-action cluster pushed to the trailing edge. On
    /// compact width (iPhone) that row overflows the screen, so we split
    /// it into two — status / config on top, host actions below — keeping
    /// every control on-screen and tappable instead of clipped off-edge.
    /// The essential toolbar always fits in one row.
    @ViewBuilder private var controlBar: some View {
#if canImport(UIKit)
        VStack(spacing: 8) {
            if compactChrome {
                // In monitor mode the iPad has no local picture overlay.
                if monitorDrivesInput {
                    floatingControls.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else if toolbarMode == .essential {
                essentialControlBar
                if !hintShown && !monitorDrivesInput && pillSession.videoReady {
                    FirstStreamHint(input: inputManager) { hintShown = true }
                }
            } else if hSizeClass == .compact {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        ForEach(toolbarParts.filter { $0 != .actions }, id: \.self) { part in
                            toolbarPart(part)
                            if part == .status { Spacer(minLength: 2) }
                        }
                    }
                    toolbarPart(.actions)
                }
            } else {
                regularControlBar
            }
        }
        .onChange(of: toolbarMode) { _, mode in
            if mode == .essential { closeToolbarPanels() }
        }
        .onChange(of: profile.toolbar) { _, toolbar in
            // A surface whose button just went away must not stay open.
            if !toolbar.shown.contains(.macKeys) { showKeys = false }
            if !toolbar.shown.contains(.systemKeyboard) { showKeyboard = false }
            if !toolbar.shown.contains(.overview) { showMinimap = false }
        }
#else
        regularControlBar
#endif
    }

    /// Single-row layout: leading config cluster, flexible gap, then the
    /// trailing host-action cluster and close button.
    private var regularControlBar: some View {
        HStack(spacing: 8) {
#if canImport(UIKit)
            ForEach(toolbarParts, id: \.self) { toolbarPart($0) }
#else
            displaysButton
            streamSettingsButton
            externalDisplayButton
            MeterReading(meter: pillSession.meter) { statusPill.accessibilityElement(children: .combine) }
                .accessibilityFocused($controlsFocused)
            // This viewer has no pairing, so it can never claim more.
            Label("Not verified", systemImage: session.identity.symbol)
                .font(.caption).foregroundStyle(.white.opacity(0.85))
                .help("This viewer can’t check the Mac’s identity. Use a trusted network.")
            Spacer()
            closeButton
#endif
        }
    }

#if canImport(UIKit)
    private var toolbarParts: [ToolbarPart] {
        ToolbarPart.visible(mode: toolbarMode, sharingMedia: companion.sharingMicrophone || companion.listening,
                            monitorAttached: monitorAttached, collapsed: compactChrome)
    }

    @ViewBuilder private func toolbarPart(_ part: ToolbarPart) -> some View {
        switch part {
        case .displays: displaysButton
        case .streamSettings: streamSettingsButton
        case .externalDisplay: externalDisplayButton
        case .status: companionButton
        case .mediaStop: mediaStopButton
        case .keyboard: if !viewOnly { actionButton(.systemKeyboard) }
        case .send: if !viewOnly { actionButton(.send) }
        case .more: moreButton
        case .actions:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: hSizeClass == .compact ? 4 : 8) { actionButtons }
                    .padding(.horizontal, hSizeClass == .compact ? 2 : 0)
            }
        case .hide: collapseButton
        case .show: collapseButton.accessibilityFocused($controlsFocused)
        case .close: closeButton
        }
    }

    /// The buttons keep their size and the status label shortens first. Like
    /// system bars, stop growing before the actions leave the screen.
    private var essentialControlBar: some View {
        HStack(spacing: 4) {
            ForEach(toolbarParts, id: \.self) { part in
                toolbarPart(part).layoutPriority(part == .status ? 0 : 1)
                if part == .status { Spacer(minLength: 0) }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private var moreButton: some View {
        Button { toolbarMode = .expanded } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline.weight(.medium)).foregroundStyle(.white)
                .frame(minHeight: 18)
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel("More")
    }

    /// The short bar has no button for these.
    private func closeToolbarPanels() {
        showMinimap = false
        showDisplaySidebar = false
        showKeys = false
        cancelInput()
    }
#endif

    /// Per-display sidebar toggle (only when the host exposes more than
    /// the unified canvas, and no external monitor is attached — its menu
    /// picks the iPad's display then). The text label collapses to the
    /// icon on compact width to save room.
    @ViewBuilder private var displaysButton: some View {
        if !session.availableDisplays.isEmpty && !monitorAttached {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showDisplaySidebar.toggle()
                }
                if showDisplaySidebar {
                    session.sendControl(.requestDisplayThumbnails)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sidebar.leading")
                        .font(.caption)
#if canImport(UIKit)
                    if hSizeClass != .compact {
                        Text("Displays").font(.caption)
                    }
#else
                    Text("Displays").font(.caption)
#endif
                }
                .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: showDisplaySidebar))
            .accessibilityLabel("Displays")
        }
    }

    /// Stream quality menu (resolution / fps / bitrate).
    private var streamSettingsButton: some View {
#if canImport(UIKit)
        StreamSettingsMenu(session: session, practicing: $practicing, priority: priority).equatable()
#else
        StreamSettingsMenu(session: session, practicing: $practicing).equatable()
#endif
    }

    /// External monitor menu (what the monitor and iPad show), only while
    /// a monitor is attached.
    @ViewBuilder private var externalDisplayButton: some View {
#if canImport(UIKit)
        if external.isMonitorConnected {
            ExternalDisplayMenu(
                controller: external,
                state: .init(external),
                onSelectIPadDisplay: { selectDisplay($0) },
                onArrange: { showDisplayArrangement = true }
            )
            .equatable()
        }
#endif
    }

    /// Host-action cluster: space switch, Mission Control, Launchpad,
    /// trackpad mode, soft keyboard, paste, minimap. UIKit-only — the Mac
    /// viewer drives these through its real menu bar instead.
    /// Without input it still leads back, to the settings and to the overview.
    @ViewBuilder private var actionButtons: some View { inputButtons }

    @ViewBuilder private var inputButtons: some View {
#if canImport(UIKit)
        if toolbarMode == .expanded {
            Button { toolbarMode = .essential } label: {
                Image(systemName: "chevron.backward.2")
                    .font(.caption).foregroundStyle(.white)
            }
            .buttonStyle(GlassButtonStyle())
            .accessibilityLabel("Fewer controls")
        }

        Button { showControls = true } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.caption).foregroundStyle(.white)
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel("Controls")

        ForEach(profile.toolbar.visible(monitorDrivesInput: monitorDrivesInput, keyboardUp: showKeyboard,
                                        watching: viewOnly),
                id: \.self) { actionButton($0) }
#endif
    }

#if canImport(UIKit)
    private func actionButton(_ item: ViewerToolbarItem) -> some View {
        toolbarButton(item).disabled((companion.viewOnly || session.movedAway) && item.actsOnMac)
    }

    @ViewBuilder private func toolbarButton(_ item: ViewerToolbarItem) -> some View {
        switch item {
        case .pointerMode:
            Button {
                profile.trackpad.toggle()
            } label: {
                Image(systemName: trackpadMode ? "cursorarrow.motionlines" : "hand.tap")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: trackpadMode))
            .accessibilityLabel(trackpadMode ? "Switch to direct touch" : "Use screen as trackpad")

        case .trackpad:
            Button {
                cancelInput()
                profile.dedicatedPad.toggle()
                cursor.position = nil
            } label: {
                Image(systemName: "rectangle.bottomthird.inset.filled")
                    .font(.subheadline).foregroundStyle(.white)
            }
            .buttonStyle(GlassButtonStyle(isActive: profile.dedicatedPad))
            .accessibilityLabel(profile.dedicatedPad ? "Hide trackpad" : "Show trackpad")

        case .macKeys:
            Button {
                showKeyboard = false
                showKeys.toggle()
            } label: {
                Text(verbatim: "Mac")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white)
            }
            .buttonStyle(GlassButtonStyle(isActive: showKeys))
            .accessibilityLabel(showKeys ? "Hide Mac keys" : "Show Mac keys")

        case .systemKeyboard:
            Button {
                showKeys = false
                showKeyboard.toggle()
            } label: {
                Image(systemName: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: showKeyboard))
            .accessibilityLabel("System keyboard")

        case .send:
            SendToMacMenu(compose: {
                draftText = ""
                draftResumed = false
                showPasteModal = true
            }, paste: handlePasteToHost, stage: stageAttachment, prepareCamera: companion.stopMedia,
                          fetch: macFiles.request).equatable()

        case .shortcuts:
            ViewerCommandBar(hostKey: ViewerProfile.key(for: host),
                             bundleID: companion.status.bundleID, appName: companion.status.appName,
                             menuPaths: companion.menuPaths,
                             connected: viewerPhase == .active && inputSession.acceptsNewInput,
                             input: inputManager, session: inputSession, resume: resumeHeld,
                             isPresented: $showCommands,
                             refresh: companion.requestCommands, runMenu: companion.runMenu)
                .environment(\.menuSearch, menuSearch)

        case .adjustSelection, .nearbyControls:
            MacAccessButton(item: item, companion: companion, controls: nearbyControls, selection: selectionAdjuster,
                            displayID: selectedDisplayID) {
                cancelInput()
                showKeyboard = false
                showKeys = false
            }
            .equatable()

        case .narration:
            Button { NarrationRecorder.shared.showsPanel = true } label: {
                Image(systemName: "waveform")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle())
            .accessibilityLabel("Record narration")

        case .overview:
            Button {
                showMinimap.toggle()
                session.thumbnailEnabled = showMinimap
            } label: {
                Image(systemName: "map")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .buttonStyle(GlassButtonStyle(isActive: showMinimap))
            .accessibilityLabel("Overview and zoom")

        case .previousSpace: hostAction("SpaceLeft", item)
        case .nextSpace: hostAction("SpaceRight", item)
        case .missionControl: hostAction("MissionControl", item)
        case .launchpad: hostAction("Launchpad", item)
        case .spotlight: hostAction("Space", modifiers: 8, item)
        }
    }

    private func hostAction(_ name: String, modifiers: UInt16 = 0, _ item: ViewerToolbarItem) -> some View {
        Button {
            _ = inputManager.tapKey(name, modifiers: modifiers)
        } label: {
            Image(systemName: item.symbol)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel(item.title)
    }
#endif

#if canImport(UIKit)
    private var floatingControls: some View {
        HStack(spacing: 4) {
            ForEach(toolbarParts, id: \.self) { toolbarPart($0) }
        }
    }

    private var companionButton: some View {
        MeterReading(meter: pillSession.meter) {
            Button { showCompanion = true } label: {
                statusPill.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Mac companion and connection status")
            .accessibilityValue([statusText, priorityNote, session.identity.label].compactMap(\.self).joined(separator: ", "))
        }
        .accessibilityFocused($controlsFocused)
    }

    @ViewBuilder private var mediaStopButton: some View {
        if companion.sharingMicrophone || companion.listening {
            Button { companion.stopMedia() } label: {
                HStack(spacing: 3) {
                    if companion.sharingMicrophone { Image(systemName: "mic.fill") }
                    if companion.listening { Image(systemName: "speaker.wave.2.fill") }
                }
                .font(.caption.bold())
                .foregroundStyle(.orange)
            }
            .buttonStyle(GlassButtonStyle())
            .accessibilityLabel("Stop shared audio and microphone")
        }
    }

    private var collapseButton: some View {
        Button {
            if !compactChrome {
                showMinimap = false
                showDisplaySidebar = false
            }
            compactChrome.toggle()
        } label: {
            Image(systemName: compactChrome ? "ellipsis" : "arrow.up.left.and.arrow.down.right")
                .foregroundStyle(.white)
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 16, minHeight: 18)
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel(compactChrome ? "Show controls" : "Hide controls")
    }
#endif

    /// Disconnect / close the stream.
    private func disconnectViewer() {
#if canImport(UIKit)
        routes.end()
        companion.stop()
        cancelInput()
#endif
        session.disconnect()
        onDisconnect?()
    }

    private var closeButton: some View {
        Button(action: disconnectViewer) {
            Image(systemName: "xmark.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white.opacity(0.7))
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel("Disconnect")
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            // Animated status dot with glow.
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .shadow(color: statusColor.opacity(0.6), radius: 4)
#if canImport(UIKit)
            Image(systemName: session.identity.symbol)
                .font(.caption).foregroundStyle(.white.opacity(0.85))
#endif
            Text(statusText)
                .lineLimit(1).minimumScaleFactor(0.72)
                .font(.system(.caption, design: .rounded, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.9))
#if canImport(UIKit)
            if let priorityNote {
                Text(priorityNote)
                    .lineLimit(2).minimumScaleFactor(0.72)
                    .font(.system(.caption2, design: .rounded))
                    .foregroundStyle(.yellow)
            }
#endif
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 36)
        .background(.ultraThinMaterial)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
        )
    }

#if canImport(UIKit)
    /// Only during the priority trial.
    private var priorityNote: String? {
        let id = monitorDrivesInput ? external.monitorDisplayID : selectedDisplayID
        let display = pillSession.availableDisplays.first { $0.id == id }
        guard priority.isReduced(picture: pillSession.canvasSize,
                                 display: display.map { CGSize(width: $0.width, height: $0.height) }) else { return nil }
        return String(localized: "Detail reduced by the connection.")
    }
#endif

    private var statusColor: Color {
        switch pillSession.state {
        case .connected:
            // Color-code by RTT quality.
            if let rtt = pillSession.rttMs {
                if rtt < 30 { return .green }
                if rtt < 80 { return .yellow }
                return .orange
            }
            return .green
        case .connecting: return .yellow
        case .disconnected: return .gray
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch pillSession.state {
        case .connected:
            let fps = Int(pillSession.stats.currentFps)
            let rtt = pillSession.rttMs.map { " · \($0)ms" } ?? ""
            // Host pipeline delay (capture → encode done), shown only
            // when the host emits FrameTiming (FLUX_FRAME_TIMING set).
            let pd = pillSession.stats.hostPdMs.map { " · pd \(Int($0.rounded()))ms" } ?? ""
#if canImport(UIKit)
            if let detail = priority.detail(picture: pillSession.canvasSize, fps: pillSession.stats.presentedFps) {
                return "\(detail)\(rtt)"
            }
#endif
            return "\(fps) fps\(rtt)\(pd)"
        case .connecting: return String(localized: "Connecting…")
        case .disconnected: return String(localized: "Disconnected")
        case .failed: return pillSession.retryAttempt > 0 ? String(localized: "Reconnecting…") : String(localized: "Connection failed")
        }
    }
}

#if canImport(UIKit)
import UIKit

// MARK: - Software cursor shape

/// Cursor updates invalidate only the small overlay that observes this model.
final class StreamCursorState: ObservableObject {
    @Published var position: CGPoint?
}

private struct StreamCursorOverlay: View {
    @ObservedObject var cursor: StreamCursorState

    var body: some View {
        // Fill the same coordinate space as the input view even when hidden.
        ZStack {
            if let pos = cursor.position {
                CursorCrosshair()
                    .frame(width: 20, height: 20)
                    .position(x: pos.x, y: pos.y)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A crosshair cursor centered on the pointer position.
struct CursorCrosshair: View {
    var body: some View {
        Canvas { ctx, size in
            let mid = CGPoint(x: size.width / 2, y: size.height / 2)
            let arm: CGFloat = size.width / 2 - 2
            let gap: CGFloat = 1
            var stroke = Path()
            // Top
            stroke.move(to: CGPoint(x: mid.x, y: mid.y - arm))
            stroke.addLine(to: CGPoint(x: mid.x, y: mid.y - gap))
            // Bottom
            stroke.move(to: CGPoint(x: mid.x, y: mid.y + gap))
            stroke.addLine(to: CGPoint(x: mid.x, y: mid.y + arm))
            // Left
            stroke.move(to: CGPoint(x: mid.x - arm, y: mid.y))
            stroke.addLine(to: CGPoint(x: mid.x - gap, y: mid.y))
            // Right
            stroke.move(to: CGPoint(x: mid.x + gap, y: mid.y))
            stroke.addLine(to: CGPoint(x: mid.x + arm, y: mid.y))

            // Black outline for contrast on any background.
            ctx.stroke(stroke, with: .color(.black), lineWidth: 2.5)
            // White inner line.
            ctx.stroke(stroke, with: .color(.white), lineWidth: 1)
        }
    }
}

// MARK: - iOS input capture representable

/// UIViewRepresentable that wraps InputCaptureView and connects it to
/// the shared InputManager. Lays transparently on top of MetalVideoView.
struct InputCaptureViewRepresentable: UIViewRepresentable {
    let inputManager: InputManager
    let canvasSize: CGSize
    var profile = ViewerProfile()
    var surfaces: NSHashTable<InputCaptureView>?
    var showKeyboard: Bool = false
    var trackpadMode: Bool = false
    var trackpadGestures: Bool = false
    var viewportScale: CGFloat = 1.0
    var viewportOffset: CGPoint = .zero
    var constrainTrackpadToCanvas: Bool = false
    var trackpadLink: InputCaptureView.TrackpadLink?
    var onLinkedDisplayActive: ((Bool) -> Void)?
    var onLinkedCursorMoved: ((CGPoint?) -> Void)?
    var onPointerMoved: ((CGPoint?) -> Void)?
    var onCanvasPointerMoved: ((CGPoint?) -> Void)?
    var onViewportChanged: ((CGFloat, CGPoint) -> Void)?

    func makeUIView(context: Context) -> InputCaptureView {
        let view = InputCaptureView()
        surfaces?.add(view)
        view.backgroundColor = .clear
        updateUIView(view, context: context)
        return view
    }

    static func dismantleUIView(_ view: InputCaptureView, coordinator: ()) {
        view.dismantle()
    }

    func updateUIView(_ view: InputCaptureView, context: Context) {
        view.dragLockEnabled = profile.dragLock
        view.followPointer = profile.followPointer
        view.trackingSpeed = profile.trackingSpeed
        view.keyClicksEnabled = profile.keyClicks
        view.keyboardLanguage = profile.keyboardLanguage
        view.inputManager = inputManager
        view.canvasSize = canvasSize
        view.showKeyboard = showKeyboard
        view.constrainTrackpadToCanvas = constrainTrackpadToCanvas
        view.trackpadMode = trackpadMode
        view.trackpadGestures = trackpadGestures
        view.onPointerMoved = onPointerMoved
        view.onCanvasPointerMoved = onCanvasPointerMoved
        view.onViewportChanged = onViewportChanged
        view.onLinkedDisplayActive = onLinkedDisplayActive
        view.onLinkedCursorMoved = onLinkedCursorMoved
        view.trackpadLink = trackpadLink
        view.adopt(profile.oneHand, assist: context.environment.inputAssist)
        // Sync viewport from minimap slider → InputCaptureView.
        if abs(view.viewportScale - viewportScale) > 0.01
            || abs(view.viewportOffset.x - viewportOffset.x) > 1
            || abs(view.viewportOffset.y - viewportOffset.y) > 1 {
            view.setViewport(scale: viewportScale, offset: viewportOffset)
        }
    }
}

/// UIViewRepresentable that hosts the MetalRenderer's CAMetalLayer.
struct MetalVideoView: UIViewRepresentable {
    @ObservedObject var session: StreamSession
    var onRenderer: ((MetalRenderer) -> Void)?

    func makeUIView(context: Context) -> MetalHostView {
        let view = MetalHostView()
        if let renderer = view.renderer { onRenderer?(renderer) }
        session.onDecodedFrame = { [weak renderer = view.renderer] pb, captureUs in
            renderer?.enqueue(pb, captureUs: captureUs)
        }
        view.renderer?.onPresented = { [weak session] captureUs, time in
            session?.picturePresented(captureUs: captureUs, at: time)
        }
        session.isPictureCovered = { [weak view] in view?.isCovered ?? true }
        return view
    }

    func updateUIView(_ view: MetalHostView, context: Context) {}

    class MetalHostView: UIView {
        var renderer: MetalRenderer?
        /// Under a sheet, or out of the window behind a full-screen one.
        var isCovered: Bool { window?.rootViewController.map { $0.presentedViewController != nil } ?? true }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            guard let r = MetalRenderer() else { return }
            renderer = r
            layer.cornerRadius = 12
            layer.masksToBounds = true
            r.setFrame(bounds)
            layer.addSublayer(r.metalLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            renderer?.setFrame(bounds)
        }

        deinit { renderer?.stop() }
    }
}
#elseif canImport(AppKit)
import AppKit

// MARK: - macOS input capture representable

/// NSViewRepresentable that wraps MacInputCaptureView and connects it to
/// the shared InputManager. Lays transparently on top of MetalVideoView.
struct MacInputCaptureViewRepresentable: NSViewRepresentable {
    let inputManager: InputManager
    let canvasSize: CGSize

    func makeNSView(context: Context) -> MacInputCaptureView {
        let view = MacInputCaptureView()
        view.inputManager = inputManager
        view.canvasSize = canvasSize
        // Become first responder so keyboard events are routed here.
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: MacInputCaptureView, context: Context) {
        view.inputManager = inputManager
        view.canvasSize = canvasSize
    }
}

/// NSViewRepresentable that hosts the MetalRenderer's CAMetalLayer.
struct MetalVideoView: NSViewRepresentable {
    @ObservedObject var session: StreamSession

    func makeNSView(context: Context) -> MetalHostView {
        let view = MetalHostView()
        session.onDecodedFrame = { [weak renderer = view.renderer] pb, captureUs in
            renderer?.enqueue(pb, captureUs: captureUs)
        }
        view.renderer?.onPresented = { [weak session] captureUs, time in
            session?.picturePresented(captureUs: captureUs, at: time)
        }
        session.isPictureCovered = { [weak view] in view?.isCovered ?? true }
        return view
    }

    func updateNSView(_ view: MetalHostView, context: Context) {}

    class MetalHostView: NSView {
        var renderer: MetalRenderer?
        /// Minimized, on another Space or fully behind other windows.
        var isCovered: Bool { window.map { !$0.occlusionState.contains(.visible) } ?? true }

        override init(frame: CGRect) {
            super.init(frame: frame)
            wantsLayer = true
            guard let r = MetalRenderer() else { return }
            renderer = r
            layer?.cornerRadius = 12
            layer?.masksToBounds = true
            r.setFrame(bounds)
            layer?.addSublayer(r.metalLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            renderer?.setFrame(bounds)
        }

        deinit { renderer?.stop() }
    }
}
#endif
