import SwiftUI

/// What is installed, what is missing, and one next step.
struct MicrophoneSetupView: View {
    @ObservedObject var setup: MicrophoneSetup
    let sharing: Bool
    @State private var checking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Phone microphone").font(.title2.bold())
            Text(headline).font(.headline).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                check("Driver installed", done: setup.facts.installedVersion != nil)
                check("Loaded by macOS", done: setup.facts.loaded)
                check("Accepts this copy of FastPort Host", done: setup.facts.testStatus.map { $0 == noErr })
            }
            Group { next }.font(.callout).fixedSize(horizontal: false, vertical: true)
            if setup.refusedPackage {
                Text("The driver package in this app isn’t signed by FastPort, so it wasn’t opened.")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Check again") { setup.refresh() }
                if setup.facts.loaded {
                    Button("Test driver") { setup.test() }.disabled(sharing)
                }
                if setup.package != nil, setup.state != .ready, setup.state != .untested, setup.state != .restart {
                    Button("Install…") {
                        checking = true
                        Task { await setup.install(); checking = false }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(checking || sharing)
                }
            }
            if setup.facts.installedVersion != nil {
                DisclosureGroup("How to remove") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. Stop sharing the phone microphone and quit FastPort Host.")
                        Text("2. In Finder, move only FastPortMicrophone.driver to the Trash. An administrator has to approve this.")
                        Text("3. Restart your Mac.")
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([setup.driver]) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .font(.callout)
            }
            Text("Installing never turns the microphone on. Sharing starts only from the phone and is off again after every disconnect.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { setup.refresh() }
    }

    private var headline: LocalizedStringKey {
        switch setup.state {
        case .missing: return "Not installed."
        case .restart: return "Installed. Restart your Mac to finish."
        case .notLoaded: return "Installed, but macOS didn’t load it."
        case .untested: return "Installed and loaded."
        case .rejected: return "Installed, but it doesn’t accept this copy of FastPort Host."
        case .update: return "Installed, but this app comes with a different version."
        case .ready: return "Ready. Choose FastPort Microphone in the app that should hear you."
        }
    }

    @ViewBuilder private var next: some View {
        switch setup.state {
        case .missing, .notLoaded, .update: installer
        case .restart: Text("Restarting is left to you, because it closes every app.")
        case .untested: Text("Test driver opens and closes one silent session. It doesn’t change the Mac’s selected input.")
        case .rejected:
            Text("If another copy of FastPort Host is open, quit it and test again. Otherwise the driver needs replacing.")
            installer
        case .ready: Text("Then turn on “Use this microphone on Mac” on the phone.")
        }
    }

    @ViewBuilder private var installer: some View {
        if setup.package == nil {
            Text("This build doesn’t include the driver. To add it yourself, follow Microphone/README.md in the FastPort source, then restart your Mac.")
        } else {
            Text("Install… opens Apple’s Installer, which asks for an administrator. FastPort never sees the password.")
        }
    }

    private func check(_ title: LocalizedStringKey, done: Bool?) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: done == nil ? "questionmark.circle" : done! ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(done == true ? Color.green : .secondary)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done == nil ? Text("Not tested") : done! ? Text("Yes") : Text("No"))
    }
}

struct MicrophoneSetupButton: View {
    @ObservedObject var setup: MicrophoneSetup
    let sharing: Bool
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { Label("Phone microphone…", systemImage: "mic") }
            .popover(isPresented: $showing) { MicrophoneSetupView(setup: setup, sharing: sharing) }
    }
}
