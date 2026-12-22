import SwiftUI

/// Viewer side of the Mac's screen covers. It shows only what the Mac confirms.
@MainActor
final class ScreenCoverModel: ObservableObject {
    @Published private(set) var state: ScreenCoverState?
    @Published private(set) var pending = false
    /// The question is asked once per viewer session.
    private(set) var confirmed = false
    var send: (ScreenCoverRequest) -> Bool = { _ in false }
    var say: (String) -> Void = { _ in }

    func setDark(_ dark: Bool) {
        if dark { confirmed = true }
        pending = send(ScreenCoverRequest(dark: dark))
    }

    /// nil when the companion detaches. The Mac restores its screens then too.
    func receive(_ payload: Data?) {
        let old = state
        pending = false
        guard let payload else {
            state = nil
            if old?.dark == true { say(String(localized: "The Mac’s screens are visible again.")) }
            return
        }
        guard let next = try? JSONDecoder().decode(ScreenCoverState.self, from: payload) else { return }
        state = next
        if next.dark, old?.dark != true {
            say(String(localized: "Mac screens dark"))
        } else if let reason = next.reason {
            say(Self.text(reason))
        }
    }

    static func text(_ reason: String) -> String {
        switch ScreenCoverReason(rawValue: reason) {
        case .local: return String(localized: "Restored at the Mac.")
        case .displaysChanged: return String(localized: "The Mac’s displays changed, so its screens are visible again.")
        case .sleep: return String(localized: "The Mac’s screens slept or woke, so the covers came off.")
        case .session: return String(localized: "The Mac was locked or switched user, so the covers came off.")
        case .timeLimit: return String(localized: "The covers reached their one-hour limit and came off.")
        case .turnedOff, .notAllowed: return String(localized: "Screen covers are turned off on the Mac.")
        case .accessibility: return String(localized: "Allow Accessibility for the host first.")
        case .picture, .notShowing: return String(localized: "Covers work only while every viewer shows the temporary display.")
        case .noScreens: return String(localized: "This Mac has no other screen to darken.")
        case .failed: return String(localized: "Couldn’t darken every screen.")
        case .wait: return String(localized: "Someone just restored the screens at the Mac. Wait 30 seconds before asking again.")
        case nil: return String(localized: "The Mac’s screens are visible again.")
        }
    }

#if os(iOS) || COMPANION_SESSION_TEST
    func bind(to companion: ViewerCompanion) {
        companion.onFeature(ScreenCoverMessage.name) { [weak self] in self?.receive($0) }
        send = { [weak companion] in companion?.send($0, to: ScreenCoverMessage.name, acting: $0.dark) ?? false }
        say = { [weak companion] in companion?.show($0) }
    }
#endif
}

#if os(iOS)
struct ScreenCoverRow: View {
    @ObservedObject var model: ScreenCoverModel
    @State private var confirming = false

    var body: some View {
        if let state = model.state {
            if state.allowed {
                Toggle(isOn: Binding(get: { state.dark }, set: { dark in
                    if dark && !model.confirmed { confirming = true } else { model.setDark(dark) }
                })) {
                    Label("Darken the Mac’s screens", systemImage: "moon.fill")
                }
                .disabled(model.pending || !(state.ready || state.dark))
                .confirmationDialog("Darken the Mac’s screens?", isPresented: $confirming, titleVisibility: .visible) {
                    Button("Darken") { model.setDark(true) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Black covers appear on the Mac’s own screens. Anyone at the Mac can remove them with a click or key press. This does not lock the Mac.")
                }
                Group {
                    if state.dark {
                        Text("Mac screens dark. The covers come off if you disconnect, change the display or after one hour.")
                    } else if state.ready {
                        Text("This hides the picture on the Mac’s own screens. It does not lock the Mac.")
                    } else {
                        Text("Covers work only while every viewer shows the temporary display.")
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("To darken the Mac’s own screens, turn on “Let a paired viewer darken these screens” in the FastPort menu on the Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}
#endif
