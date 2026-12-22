import CoreImage.CIFilterBuiltins
import SwiftUI

struct HostCompanionControls: View {
    @ObservedObject var companion: HostCompanion
    @ObservedObject var clipboard: MacClipboardBridge
    let streaming: Bool
    @State private var pairing = false
    @State private var revoking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if companion.enabled {
                HStack {
                    Label(companion.connected ? "Viewer paired and connected" : "Viewer pairing enabled",
                          systemImage: "iphone.gen3.radiowaves.left.and.right")
                        .font(.caption.weight(.medium))
                    Spacer()
                    Button("Revoke", role: .destructive) { revoking = true }
                        .controlSize(.small)
                }
                .confirmationDialog("Revoke all viewer pairings?", isPresented: $revoking) {
                    Button("Revoke access", role: .destructive) { companion.revoke() }
                } message: {
                    Text("This stops shared audio, the phone microphone and the temporary display. The main video stream stays on.")
                }
            }
            if companion.connected {
                Button("Send copied text to viewer") { clipboard.sendCurrent() }
                Toggle("Share new text copies for this session",
                       isOn: Binding(get: { clipboard.sharing }, set: clipboard.setSharing))
                    .toggleStyle(.checkbox)
                    .disabled(!companion.status.accessibility && !clipboard.sharing)
                if clipboard.sharing {
                    Text("Copies in supported apps go to the paired viewer until you disconnect.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = clipboard.note {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if companion.status.listening || companion.status.microphone {
                HStack {
                    if companion.status.listening {
                        Label(companion.status.quiet ? "Quiet audio" : "Sharing audio", systemImage: "speaker.wave.2.fill")
                    }
                    if companion.status.microphone {
                        Label("Phone mic", systemImage: "mic.fill")
                    }
                }
                .font(.caption)
                .foregroundStyle(.orange)
            }
            if companion.status.displayID != nil {
                Label("Adaptive display in use", systemImage: "display.2").font(.caption)
            }
            if companion.enabled {
                ScreenCoverControls(cover: HostFeatures.screenCover)
                MicrophoneSetupButton(setup: HostFeatures.microphoneSetup, sharing: companion.status.microphone)
            }
            if !streaming {
                Button {
                    pairing = true
                } label: {
                    Label("Pair iPhone or iPad…", systemImage: "qrcode")
                }
                .popover(isPresented: $pairing) {
                    HostPairingView(companion: companion, pairing: $pairing)
                }
            } else if !companion.connected {
                Text(companion.enabled ? "Waiting for a paired viewer on TCP 9003." :
                     "Stop streaming to pair a viewer for audio, Mac commands and adaptive displays.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let notice = companion.notice {
                Text(notice).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: streaming) { _, active in if active { pairing = false } }
    }
}

private struct HostPairingView: View {
    @ObservedObject var companion: HostCompanion
    @Binding var pairing: Bool
    @State private var code: String?
    @State private var showText = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair your viewer").font(.title2.bold())
            if let code {
                Text("On your iPhone or iPad, tap Pair Mac and scan this code. Then close this panel and start streaming.")
                if let qr = qrCode(code) {
                    Image(decorative: qr, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 218, height: 218)
                        .padding(20)
                        .background(.white, in: RoundedRectangle(cornerRadius: 10))
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Viewer pairing code")
                }
                DisclosureGroup("Enter code manually", isExpanded: $showText) {
                    Text(verbatim: code)
                        .font(.caption.monospaced()).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Keep this code private. It stays valid until you revoke access.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("A paired device can request a temporary display, see supported commands for the active app, move its window, listen to system audio, copy text to this Mac and send microphone audio while streaming.")
                Text("Only pair devices you control. You can revoke access from the menu bar at any time.")
                    .foregroundStyle(.secondary)
                if let notice = companion.notice { Text(notice).foregroundStyle(.orange) }
            }

            HStack {
                Spacer()
                Button(code == nil ? "Cancel" : "Done") { pairing = false }
                if code == nil {
                    Button("Show pairing code") {
                        code = companion.pairingCode(address: HostManager.localIPv4Address() ?? "")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .privacySensitive()
        .padding(20)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: code != nil) {
            guard code != nil else { return }
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            pairing = false
        }
        .onDisappear { code = nil }
    }

    private func qrCode(_ value: String) -> CGImage? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(value.utf8)
        generator.correctionLevel = "M"
        guard let image = generator.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
