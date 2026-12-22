#if os(iOS)
import SwiftUI

/// Stays up for as long as the Mac refuses input, so dead controls have a
/// reason beside them.
struct ViewOnlyBanner: View {
    var body: some View {
        Label("View only. The Mac’s owner turned off remote input.", systemImage: "eye")
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 12)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
    }

    static func announce(_ blocked: Bool) {
        let text = blocked ? String(localized: "View only. The Mac’s owner turned off remote input.")
                           : String(localized: "Remote input is on again.")
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}
#endif
