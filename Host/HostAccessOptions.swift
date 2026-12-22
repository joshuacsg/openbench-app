import SwiftUI

/// Consent for the features that send names from other apps to the viewer.
struct HostAccessOptions: View {
    @ObservedObject private var menus = HostOption.menuSearch
    @ObservedObject private var controls = HostOption.nearbyControls

    var body: some View {
        option("Let paired viewers search app menus", isOn: $menus.isOn,
               detail: "Matching menu titles go to the paired viewer. They can include names of recent documents, windows and bookmarks.")
        option("Let paired viewers list nearby controls", isOn: $controls.isOn,
               detail: "Sends the names and positions of up to nine controls near a tap. Values and document text are not sent.")
    }

    private func option(_ title: LocalizedStringKey, isOn: Binding<Bool>, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: isOn).toggleStyle(.checkbox)
            Text(detail)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
    }
}
