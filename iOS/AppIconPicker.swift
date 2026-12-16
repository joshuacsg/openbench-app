import SwiftUI

/// Use the system's selected name as the source of truth, including after
/// restoring a backup or changing the icon in another window.
struct AppIconPicker: View {
    private enum Choice: String, CaseIterable, Identifiable {
        case classic = "AppIcon", midnight = "Midnight", sunrise = "Sunrise"
        var id: Self { self }
        var alternate: String? { self == .classic ? nil : rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .classic: "Classic"
            case .midnight: "Midnight"
            case .sunrise: "Sunrise"
            }
        }
    }

    @State private var current = UIApplication.shared.alternateIconName
    @State private var pending: Choice?
    @State private var failed = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        List {
            Section {
                ForEach(Choice.allCases) { choice in
                    Button {
                        guard current != choice.alternate, pending == nil else { return }
                        pending = choice
                        Task { @MainActor in
                            defer { pending = nil }
                            do {
                                try await UIApplication.shared.setAlternateIconName(choice.alternate)
                                current = UIApplication.shared.alternateIconName
                            } catch { failed = true }
                        }
                    } label: {
                        HStack(spacing: 16) {
                            Image(choice.rawValue + "Preview")
                                .resizable()
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                                .accessibilityHidden(true)
                            Text(choice.title).foregroundStyle(.primary)
                            Spacer()
                            if pending == choice { ProgressView() }
                            else if current == choice.alternate {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.title3).foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(pending != nil)
                    .accessibilityAddTraits(current == choice.alternate ? .isSelected : [])
                }
            } footer: {
                Text("Choose the icon shown on your Home Screen.")
            }
        }
        .navigationTitle("App icon")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: phase) { _, value in
            if value == .active { current = UIApplication.shared.alternateIconName }
        }
        .alert("Couldn’t change the app icon. Try again.", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }
}
