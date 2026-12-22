import SwiftUI

extension ScreenCoverFeature {
    convenience init(cover: ScreenCoverController, companion: HostCompanion, manager: HostManager) {
        self.init(cover: cover, temporary: { [weak companion, weak manager] in
            manager?.virtualDisplay.isAdaptive == true ? companion?.status.displayID : nil
        }, virtual: { [weak manager] in
            Set([manager?.virtualDisplay.display?.displayID].compactMap { $0 })
        }, engine: { [weak manager] in manager?.engineProcessID })
        manager.engineOutputObservers.append { [weak self] in self?.engineOutput($0) }
    }
}

/// The owner's switch and the menu's way out.
struct ScreenCoverControls: View {
    @ObservedObject var cover: ScreenCoverController

    var body: some View {
        if cover.covered > 0 {
            Button("Restore screens") { cover.restore(.local) }
        }
        Toggle("Let a paired viewer darken these screens", isOn: $cover.allowed)
            .toggleStyle(.checkbox)
        if cover.allowed {
            Text("While a viewer uses the temporary display, it can put black covers on these screens. A click or any key here removes them. This does not lock the Mac.")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
