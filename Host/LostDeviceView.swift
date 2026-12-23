import SwiftUI

struct LostDeviceButton: View {
    @ObservedObject var lostDevice: LostDevice
    let engine: EngineControl
    @State private var open = false

    var body: some View {
        Button("Lost a device?") { open = true }
            .popover(isPresented: $open) {
                LostDeviceView(lostDevice: lostDevice, engine: engine, open: $open)
            }
            .onChange(of: open) { _, open in if !open { lostDevice.dismiss() } }
    }
}

private struct LostDeviceView: View {
    @ObservedObject var lostDevice: LostDevice
    let engine: EngineControl
    @Binding var open: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch lostDevice.phase {
            case .idle:
                Text("Stop sharing and remove all paired devices?").font(.headline)
                Text("Stream turns off. Every iPhone and iPad must pair again, including ones you still have.")
                HStack {
                    Spacer()
                    Button("Cancel") { open = false }.keyboardShortcut(.cancelAction)
                    Button("Stop and remove all", role: .destructive, action: run)
                }
            case .working:
                HStack { ProgressView().controlSize(.small); Text("Stopping…") }
            case .done(let result):
                Text(result.finished ? "Sharing is off" : "Not finished").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                check("Stream is off", result.streamOff,
                      "Stream may still be running. Quit FastPort Host or restart this Mac.")
                check("Paired access is off", result.linkClosed,
                      "Something still answers on TCP 9003. Quit FastPort Host.")
                check("Old pairing key deleted", result.keyDeleted, "Unlock Keychain to delete the old key.")
                Divider()
                LostDeviceLimit(engine: engine)
                Text("Files and text already copied to the lost device can’t be removed from here. Use Find My to lock or erase it.")
                HStack {
                    Spacer()
                    if !result.finished { Button("Try again", action: run) }
                    Button("Done") { open = false }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 340)
    }

    private func run() { Task { await lostDevice.run() } }

    private func check(_ title: LocalizedStringKey, _ passed: Bool, _ fix: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(passed ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange))
                .accessibilityValue(passed ? Text("Yes") : Text("No"))
            if !passed { Text(fix).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Unless the engine keeps unpaired viewers out, the base stream asks nobody who
/// they are, so removing a pairing can't keep a device out. Say which it is here
/// and once more when Stream is switched on again.
struct LostDeviceLimit: View {
    @ObservedObject var engine: EngineControl

    var body: some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }

    private var text: LocalizedStringKey {
        if engine.keepsOthersOut {
            return "Only paired viewers can connect is on, so the lost device can’t connect again. Pair the devices you still have before you turn Stream on."
        }
        return "If you turn Stream on again, a device that can reach this Mac may still connect without pairing. Keep Stream off, or change your Wi-Fi or VPN access first."
    }
}

/// Stream's switch. After a lost device the first switch-on asks once more.
struct StreamSwitch: View {
    @ObservedObject var manager: HostManager
    @State private var confirming = false

    var body: some View {
        Toggle("Stream", isOn: Binding(get: { manager.isRunning }, set: { on in
            if on && manager.onHold { confirming = true } else { manager.isRunning = on }
        }))
        .toggleStyle(.switch)
        .popover(isPresented: $confirming) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Turn Stream on again?").font(.headline)
                LostDeviceLimit(engine: manager.engine)
                HStack {
                    Spacer()
                    Button("Cancel") { confirming = false }.keyboardShortcut(.cancelAction)
                    Button("Turn on Stream") {
                        confirming = false
                        manager.releaseHold()
                        manager.isRunning = true
                    }
                }
            }
            .padding(20)
            .frame(width: 320)
        }
    }
}
