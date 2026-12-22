import SwiftUI

/// The Mac's own description of its microphone driver. Older hosts send none.
@MainActor
final class MicrophoneSetupModel: ObservableObject {
    @Published private(set) var state: MicrophoneSetupState?

    func receive(_ payload: Data?) {
        state = payload.flatMap { try? JSONDecoder().decode(MicrophoneSetupStatus.self, from: $0) }
            .flatMap { MicrophoneSetupState(rawValue: $0.state) }
    }

    static func text(_ state: MicrophoneSetupState?) -> String {
        switch state {
        case .missing: return String(localized: "The FastPort Microphone driver isn’t installed on your Mac. Choose Phone microphone… in the Mac’s FastPort menu.")
        case .restart: return String(localized: "The microphone driver is installed. Restart your Mac to finish.")
        case .notLoaded: return String(localized: "Your Mac didn’t load the microphone driver. Choose Phone microphone… in the Mac’s FastPort menu.")
        case .rejected: return String(localized: "The microphone driver doesn’t accept this copy of FastPort Host. Choose Phone microphone… in the Mac’s FastPort menu.")
        case .untested, .update, .ready, nil:
            return String(localized: "Install the optional FastPort Microphone driver on your Mac, then reconnect.")
        }
    }

#if os(iOS) || COMPANION_SESSION_TEST
    func bind(to companion: ViewerCompanion) {
        companion.onFeature(MicrophoneSetupStatus.name) { [weak self] in self?.receive($0) }
    }
#endif
}

#if os(iOS)
struct MicrophoneSetupNote: View {
    @ObservedObject var model: MicrophoneSetupModel
    var body: some View { Text(MicrophoneSetupModel.text(model.state)).foregroundStyle(.secondary) }
}
#endif
