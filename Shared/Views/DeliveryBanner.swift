#if canImport(UIKit)
import SwiftUI

/// Shown over the picture for a draft whose delivery was interrupted. It never
/// shows the text, because other people may see the screen.
struct DeliveryBanner: View {
    let state: PendingSubmission.State
    let open: () -> Void
    let discard: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if state == .unknown { Label("Delivery unknown", systemImage: "questionmark.circle").font(.headline) }
                if let message = state.message { Text(message).font(.subheadline) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            let row = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
            row {
                Button("Open draft", action: open).buttonStyle(.borderedProminent)
                Button("Discard", role: .destructive, action: discard).buttonStyle(.bordered)
            }
        }
        .padding(14)
        .frame(maxWidth: 440, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .keepsTouches()
        .padding(.horizontal, 12)
        .onAppear { announce() }
        .onChange(of: state) { _, _ in announce() }
    }

    private func announce() {
        if let summary = state.summary { UIAccessibility.post(notification: .announcement, argument: summary) }
    }
}
#endif
