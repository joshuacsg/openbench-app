import SwiftUI

extension ViewerToolbarItem {
    var title: LocalizedStringKey {
        switch self {
        case .pointerMode: "Touch or trackpad"
        case .trackpad: "Separate trackpad"
        case .macKeys: "Mac keys"
        case .systemKeyboard: "System keyboard"
        case .send: "Send to Mac"
        case .shortcuts: "Shortcuts"
        case .adjustSelection: "Adjust selection"
        case .nearbyControls: "Nearby controls"
        case .narration: "Record narration"
        case .overview: "Overview and zoom"
        case .previousSpace: "Previous Space"
        case .nextSpace: "Next Space"
        case .missionControl: "Mission Control"
        case .launchpad: "Launchpad"
        case .spotlight: "Spotlight"
        }
    }

    var symbol: String {
        switch self {
        case .pointerMode: "hand.tap"
        case .trackpad: "rectangle.bottomthird.inset.filled"
        case .macKeys: "command"
        case .systemKeyboard: "keyboard"
        case .send: "paperclip"
        case .shortcuts: "command.square.fill"
        case .adjustSelection: "selection.pin.in.out"
        case .nearbyControls: "scope"
        case .narration: "waveform"
        case .overview: "map"
        case .previousSpace: "rectangle.lefthalf.inset.filled.arrow.left"
        case .nextSpace: "rectangle.righthalf.inset.filled.arrow.right"
        case .missionControl: "rectangle.3.group"
        case .launchpad: "square.grid.3x3"
        case .spotlight: "magnifyingglass"
        }
    }
}

struct ToolbarEditor: View {
    @Binding var layout: ToolbarLayout

    var body: some View {
        List {
            Section {
                ForEach(layout.shown, id: \.self) { item in
                    row(item, shown: true)
                        .accessibilityActions {
                            let index = layout.shown.firstIndex(of: item) ?? 0
                            if index > 0 { Button("Move Up") { move(item, by: -1) } }
                            if index + 1 < layout.shown.count { Button("Move Down") { move(item, by: 1) } }
                        }
                }
                .onMove { layout.move(from: $0, to: $1) }
            } header: {
                Text("Shown")
            } footer: {
                Text("Connection, sharing, display and Close buttons always stay visible.")
            }
            if !layout.hidden.isEmpty {
                Section("Hidden") {
                    ForEach(layout.hidden, id: \.self) { row($0, shown: false) }
                }
            }
            Section {
                Button("Reset toolbar") { withAnimation { layout = ToolbarLayout() } }
                    .disabled(layout == ToolbarLayout())
            }
        }
        // Drag handles are always available here. Nothing can be deleted.
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Customize toolbar")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ item: ViewerToolbarItem, shown: Bool) -> some View {
        Toggle(isOn: Binding(get: { shown }, set: { value in
            withAnimation { layout.setHidden(item, !value) }
        })) {
            Label(item.title, systemImage: item.symbol)
        }
        .deleteDisabled(true)
        .accessibilityAction(named: shown ? Text("Hide") : Text("Show")) { layout.setHidden(item, shown) }
    }

    private func move(_ item: ViewerToolbarItem, by step: Int) {
        guard let index = layout.shown.firstIndex(of: item) else { return }
        layout.move(from: IndexSet(integer: index), to: step > 0 ? index + 2 : index - 1)
        guard let position = layout.shown.firstIndex(of: item) else { return }
        AccessibilityNotification.Announcement(
            String(localized: "Position \(position + 1) of \(layout.shown.count)")).post()
    }
}
