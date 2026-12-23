import SwiftUI

struct CompanionSettings: View {
    @ObservedObject var companion: ViewerCompanion
    @Binding var profile: ViewerProfile
    let name: String
    let displays: [DisplayInfo]
    let request: AdaptiveRequest?
    let monitorAttached: Bool
    let identity: HostIdentity
    /// The Mac asked for a proof on this connection, so it checks devices too.
    var checksDevices = false
    var sharingEndsAt: Date? = nil
    var power: ViewerPower? = nil
    let check: RemoteCheckSource
    let files: MacFiles
    let metered: Bool
    let handoff: ViewerHandoff
    var routes: ViewerRoutes?

    @EnvironmentObject private var recorder: FailureRecorder
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var addressCheck: Task<Void, Never>?
    @State private var confirmingForget = false
    @State private var asDefault = false
    @State private var report: FailureRecord?
    @State private var showingReport = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent {
                        Text(name).foregroundStyle(.secondary)
                    } label: {
                        Label("Mac", systemImage: "desktopcomputer")
                    }
                    if let label = identity.label { Label(label, systemImage: identity.symbol) }
                    connection
                    if companion.ready, let end = sharingEndsAt {
                        Label("Sharing ends at \(end, format: .dateTime.hour().minute())", systemImage: "clock")
                    }
                    if let notice = companion.notice {
                        Label(notice, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                    }
                } footer: {
                    if checksDevices {
                        Text("Verification confirms that you reached the Mac you paired. This Mac also accepts only paired devices. Neither makes streaming over the public internet safe.")
                    } else {
                        Text("Verification confirms that you reached the Mac you paired. It doesn’t make streaming over the public internet safe, and the Mac doesn’t check this device.")
                    }
                }
                if companion.state != .unpaired && companion.state != .missingCertificate { remoteCheck }
                if companion.ready {
                    SharedJobLink(model: files.job, fetcher: files.fetcher, mac: name, metered: metered, close: { dismiss() })
                        .disabled(companion.viewOnly)
                    workspace
                    app
                    sound
                    mic
                }
                if let power { PowerSection(power: power, viewOnly: companion.viewOnly) }
                if let routes, identity.phase == .verified {
                    ViewerNetworks(routes: routes, check: $addressCheck)
                }
                if companion.state != .unpaired && companion.state != .missingCertificate {
                    Section {
                        Button("Forget pairing", role: .destructive) { confirmingForget = true }
                            .confirmationDialog("Forget this pairing?", isPresented: $confirmingForget, titleVisibility: .visible) {
                                Button("Forget pairing", role: .destructive) { companion.forget() }
                            }
                    } footer: {
                        Text("Removing this pairing stops shared audio and releases the temporary display. The video stream stays available.")
                    }
                }
            }
            .navigationTitle("Mac companion")
            // The sheet owns the check. Rows can disappear as the list scrolls.
            .onDisappear { addressCheck?.cancel() }
            .onChange(of: phase) { _, phase in
                if phase == .background { addressCheck?.cancel() }
            }
            .onChange(of: identity.phase) { _, state in
                if state != .verified { addressCheck?.cancel() }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear {
                asDefault = companion.status.defaultInput
            }
        }
    }

    @ViewBuilder private var connection: some View {
        switch companion.state {
        case .unpaired:
            Label("Pair to use adaptive displays, Mac menus and audio.", systemImage: "qrcode.viewfinder")
            Text("End this session and stop streaming on your Mac. From the Mac menu bar choose Pair iPhone or iPad, then use Pair Mac on the host list.")
                .font(.callout).foregroundStyle(.secondary)
        case .connecting:
            HStack { ProgressView(); Text("Checking pairing…") }
        case .ready:
            Label("Companion connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .missingCertificate:
            Text("The viewer couldn’t identify the active video stream. Reconnect to the Mac.")
        case .offline, .busy:
            if companion.state == .busy {
                HandoffRows(handoff: handoff) { companion.retryNow() }
            } else {
                Text("Check that pairing is enabled on the Mac and that TCP port 9003 is reachable. If the Mac revoked access, pair again.")
                Button("Try again") { companion.retryNow() }
            }
            Button("Prepare report…") {
                report = recorder.report(companion.state.failure)
                showingReport = true
            }
            .navigationDestination(isPresented: $showingReport) {
                SupportReportView(record: report)
            }
        }
    }

    private var remoteCheck: some View {
        Section {
            NavigationLink {
                RemoteCheckView(source: check, companion: companion)
            } label: {
                Label("Remote check", systemImage: "checklist")
            }
            .disabled(monitorAttached || companion.viewOnly)
        } footer: {
            if monitorAttached {
                Text("Disconnect your external monitor to run the check.")
            } else {
                Text("Before you leave, test the picture and the paired link on this route.")
            }
        }
    }

    @ViewBuilder private var workspace: some View {
        Section {
            if companion.status.supportsDisplay {
                Picker("Desktop size", selection: $profile.displaySize) {
                    ForEach(AdaptiveRequest.sizes, id: \.self) { edge in
                        Text(verbatim: "\(edge) pt").tag(edge)
                    }
                }
                Toggle("Match the viewer’s shape", isOn: $profile.followViewport)
                Toggle("Resize automatically", isOn: Binding(get: { profile.resizesItself },
                                                             set: { profile.autoResize = $0 }))
                    .disabled(!profile.followViewport)
                Toggle("Start when I connect", isOn: $profile.startAdaptive)
                if let request {
                    LabeledContent("Resolution", value: "\(request.points) pt · 2×")
                        .font(.callout)
                }
                if companion.resizing {
                    HStack { ProgressView(); Text("Updating display…") }
                } else if companion.status.displayID != nil {
                    if companion.offersResize(to: request, monitorAttached: monitorAttached) {
                        ResizeToFitButton(companion: companion, request: request)
                    }
                    Button("Restore Mac workspace") { companion.restoreDisplay() }
                } else {
                    Button {
                        companion.resizeNow(request, starting: true)
                    } label: {
                        Label("Start adaptive display", systemImage: "display.and.arrow.down")
                    }
                    .disabled(request == nil || monitorAttached || companion.viewOnly)
                }
                if companion.status.displayID != nil {
                    ScreenCoverRow(model: companion.screenCover).disabled(companion.viewOnly)
                }
            } else {
                Text("This Mac doesn’t support virtual displays.")
            }
        } header: {
            Text("Temporary display")
        } footer: {
            if monitorAttached {
                Text("Disconnect your external monitor to start an adaptive display.")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Smaller sizes make text larger. Disable matching for a fixed 16∶10 desktop, which never resizes by itself. Resizing briefly restarts streaming and stops shared audio. Disconnecting releases the extra screen.")
                    Text("Start when I connect creates a temporary display each time you connect to this Mac. macOS decides where windows go.")
                }
            }
        }
    }

    @ViewBuilder private var app: some View {
        Section {
            if !companion.status.appName.isEmpty {
                LabeledContent("Active app", value: companion.status.appName)
            }
            Toggle("Show keyboard for text fields", isOn: $profile.autoKeyboard)
                .disabled(!companion.status.accessibility)
            if companion.reportsFocusedDisplay {
                Toggle("Point to dialogs on other displays", isOn: $profile.pointToDialogs)
            }
            if displays.count > 1 {
                WindowMenu(displays: displays, move: companion.moveWindow).equatable()
                    .disabled(!companion.status.accessibility || companion.status.bundleID.isEmpty || companion.viewOnly)
            }
        } header: {
            Text("Mac apps")
        } footer: {
            if companion.status.accessibility {
                Text("Use the shortcut bar to search supported menu items. Protected fields and some apps don’t report focus.")
            } else {
                Text("Allow Accessibility for the host in Mac System Settings to use Mac menu items, text focus and window movement.")
            }
        }
    }

    private var sound: some View {
        Section {
            ListeningCard(companion: companion)
            Toggle(isOn: Binding(get: { companion.listening },
                                 set: { companion.setListening($0, quiet: companion.quiet && companion.status.supportsQuiet) })) {
                Label("Listen to Mac audio", systemImage: "speaker.wave.2")
            }
            if companion.status.supportsQuiet {
                Toggle("Quiet on Mac", isOn: Binding(get: { companion.quiet }, set: { companion.setQuiet($0) }))
            }
            if companion.listening && !companion.status.listening {
                HStack { ProgressView(); Text("Waiting for Mac audio…") }
            }
        } header: {
            Text("Mac audio")
        } footer: {
            Text("Quiet mode silences captured sound on the Mac while you listen. It requires macOS 14.2 or later.")
        }
    }

    private var mic: some View {
        Section {
            if companion.status.supportsMicrophone {
                Toggle(isOn: Binding(get: { companion.sharingMicrophone },
                                     set: { companion.setMicrophone($0, useAsDefault: asDefault) })) {
                    Label("Use this microphone on Mac", systemImage: "mic")
                }
                .disabled(companion.viewOnly)
                Toggle("Use as Mac’s default input", isOn: $asDefault)
                    .disabled(companion.sharingMicrophone)
                if companion.sharingMicrophone && !companion.status.microphone {
                    HStack { ProgressView(); Text("Starting microphone…") }
                }
            } else {
                MicrophoneSetupNote(model: companion.microphoneSetup)
            }
        } header: {
            Text("Microphone")
        } footer: {
            if companion.status.supportsMicrophone {
                Text("Select FastPort Microphone in a Mac app or temporarily use it as the default. Other apps with microphone access can listen. Returning to the background stops sharing.")
            }
        }
    }
}

/// Equatable, because the live picture redraws this sheet, and rebuilding an
/// open menu loses the tap on its item.
private struct WindowMenu: View, Equatable {
    let displays: [DisplayInfo]
    let move: (UInt32?) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.displays == rhs.displays }

    var body: some View {
        Menu {
            Button("Next display") { move(nil) }
            ForEach(displays) { display in
                Button { move(display.id) } label: {
                    Text(display.name.isEmpty ? "Display \(display.id)" : "\(display.name) · \(display.width) × \(display.height)")
                }
            }
        } label: {
            Label("Move focused window", systemImage: "macwindow.on.rectangle")
        }
    }
}
