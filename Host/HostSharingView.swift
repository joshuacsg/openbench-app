import SwiftUI

/// Everything being shared, one row each, with a way to end it.
struct HostSharingView: View {
    @ObservedObject var sharing: HostSharing

    var body: some View {
        let state = sharing.state
        if !state.rows.isEmpty {
            section("Sharing now") {
                ForEach(state.rows, id: \.self) { row(for: $0, state) }
            }
        } else if let last = sharing.log.last {
            section(sharing.log.unexpected ? "The last session ended unexpectedly" : "Last session") {
                if let date = last.endedAt {
                    Text(date, format: .dateTime.month().day().hour().minute())
                        .font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(SharingItem.allCases.filter { last.items[$0] != nil }, id: \.self) { item in
                    summary(item, last.items[item] ?? .check)
                }
                Button("Clear") { sharing.clear() }.controlSize(.small)
            }
        }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    @ViewBuilder
    private func row(for row: SharingState.Row, _ state: SharingState) -> some View {
        switch row {
        case .screen:
            active(.screen, screenTitle(state), "display", stop: "Stop Stream")
        case .paired:
            Label("Paired viewer attached", systemImage: "checkmark.shield").font(.caption)
        case .unverified:
            Label("Includes a viewer that isn’t verified", systemImage: "exclamationmark.shield")
                .font(.caption).foregroundStyle(.orange)
        case .item(.audio):
            active(.audio, state.quiet ? "Sending Mac audio (quiet on this Mac)" : "Sending Mac audio",
                   "speaker.wave.2.fill")
        case .item(.microphone):
            active(.microphone, state.defaultInput ? "Using the phone’s microphone as default input"
                   : "Using the phone’s microphone", "mic.fill")
        case .item(.clipboard):
            active(.clipboard, "Sharing new text copies", "doc.on.clipboard")
        case .item(.display):
            active(.display, "Temporary display in use", "display.2", stop: "Remove")
        case .item(.cover):
            active(.cover, "This Mac’s screens are covered", "moon.fill", stop: "Restore screens")
        case .item(.fileToMac):
            active(.fileToMac, "Receiving a file from the viewer", "arrow.down.doc")
        case .item(.fileFromMac):
            active(.fileFromMac, "Sending a file to the viewer", "arrow.up.doc")
        case .item(.job):
            active(.job, "Sharing a job’s output", "doc.badge.clock", stop: "Stop sharing")
        case .item(.screen): EmptyView()
        }
    }

    private func screenTitle(_ state: SharingState) -> LocalizedStringKey {
        if state.stopping { return "Viewers may be connected" }
        return switch state.viewers {
        case .none: "Screen: waiting for a viewer"
        case .connected(1): "Screen: viewer connected"
        case .connected(let count): "Screen: \(count) viewers connected"
        case .uncertain: "Viewers may be connected"
        }
    }

    private func active(_ item: SharingItem, _ title: LocalizedStringKey, _ image: String,
                        stop: LocalizedStringKey = "Stop") -> some View {
        let phase = sharing.stops.phase(item)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Label(title, systemImage: image)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if phase == .none {
                    Button(stop) { sharing.stop(item) }
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                        // "Stop" alone doesn't say what it stops.
                        .accessibilityHint(Text(title))
                } else if phase == .stopping {
                    Text("Stopping…").font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if phase == .failed {
                if item == .screen {
                    warning("Stream may still be running. Quit FastPort Host or restart this Mac.")
                } else {
                    HStack {
                        warning("Couldn’t stop. Turn off Stream.")
                        Button("Stop Stream") { sharing.stop(.screen) }
                            .controlSize(.small)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    private func warning(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ item: SharingItem, _ outcome: LastSharing.Outcome) -> some View {
        Label {
            Text(outcome == .open ? "Checking…" : outcome == .check ? fix(item) : normal(item, outcome))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: outcome == .check ? "exclamationmark.triangle"
                  : outcome == .open ? "ellipsis.circle" : "checkmark.circle")
        }
        .font(.caption)
        .foregroundStyle(outcome == .check ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
    }

    private func normal(_ item: SharingItem, _ outcome: LastSharing.Outcome) -> LocalizedStringKey {
        switch item {
        case .screen: "Screen: sharing stopped"
        case .audio: "Audio: back to normal"
        case .microphone: outcome == .restored ? "Microphone: previous input restored" : "Microphone: off"
        case .clipboard: "Clipboard sharing: off"
        case .display: "Temporary display: removed"
        case .cover: "Screen covers: removed"
        case .fileToMac: "File from viewer: transfer ended"
        case .fileFromMac: "File to viewer: transfer ended"
        case .job: "Shared job: not available while Stream is off"
        }
    }

    private func fix(_ item: SharingItem) -> LocalizedStringKey {
        switch item {
        case .screen: "Check this: Stream may still be running. Restart this Mac to be sure."
        case .audio: "Check this: play a sound to make sure you can hear this Mac."
        case .microphone: "Check this: choose your input in Sound settings."
        case .clipboard: "Check this: turn off Stream to stop sharing copies."
        case .display: "Check this: look for an extra display in Displays settings."
        case .cover: "Check this: quit FastPort Host to remove the screen covers."
        case .fileToMac, .fileFromMac: "Check this: quit FastPort Host to end the file transfer."
        case .job: "Check this: stop sharing the job’s output in this menu."
        }
    }
}
