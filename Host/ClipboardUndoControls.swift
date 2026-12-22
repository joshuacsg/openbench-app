import SwiftUI

struct ClipboardUndoControls: View {
    @ObservedObject var undo: ClipboardUndo

    var body: some View {
        Toggle("Offer to undo a replaced clipboard", isOn: Binding(get: { undo.enabled }, set: undo.setEnabled))
            .toggleStyle(.checkbox)
        if undo.enabled {
            Text("Keeps one plain-text item in memory on this Mac for up to two minutes. It is never sent to the viewer.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if undo.needsAccess {
            Text("Allow clipboard access for FastPort Host in System Settings to use this.")
                .font(.caption2).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let until = undo.offeredUntil, until > .now {
            HStack {
                Button("Restore previous clipboard") { undo.restoreFromMac() }
                Text(timerInterval: .now...until, countsDown: true)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        if let note = undo.note {
            Text(note).font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
