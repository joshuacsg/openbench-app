import SwiftUI

struct HostPowerControls: View {
    @ObservedObject var actions: HostPowerActions

    var body: some View {
        // Without a pairing there is nobody to allow this for.
        if actions.paired {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                Text("Lock and sleep").font(.caption).foregroundStyle(.secondary)
                toggle("Let paired viewers lock this Mac", .lock)
                    .disabled(!actions.canLock && !actions.consents.contains(.lock))
                if !actions.canLock {
                    Text("Locking needs Accessibility permission for FastPort Host.")
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                toggle("Let paired viewers put this Mac to sleep", .sleep)
                Text("You may need to be at this Mac to unlock or wake it.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let notice = actions.notice {
                    Text(notice).font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .controlSize(.small)
        }
    }

    /// Shows what is true, so it stays off until the owner has confirmed.
    private func toggle(_ title: LocalizedStringKey, _ action: PowerAction) -> some View {
        Toggle(title, isOn: Binding(get: { actions.consents.contains(action) }, set: { on in
            if on { Task { await actions.allow(action) } } else { actions.withdraw(action) }
        }))
        .toggleStyle(.checkbox)
    }
}
