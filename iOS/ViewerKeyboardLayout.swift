import Combine
import Foundation

/// The paired Mac's keyboard layout for this stream. nil means the QWERTY deck
/// and shortcuts sent as they are, which is also what an unpaired or older Mac
/// gets.
@MainActor
final class ViewerKeyboardLayout: ObservableObject {
    /// What the deck and shortcuts follow now.
    @Published private(set) var active: KeyboardLayoutMap?
    /// This Mac reports its layout, so the preference does something.
    @Published private(set) var reported = false
    private weak var input: InputManager?
    private var latest: KeyboardLayoutMap? { didSet { follow() } }

    var enabled = true {
        didSet { if enabled != oldValue { follow() } }
    }

    /// A lost link keeps the last layout. The next report replaces it.
    func receive(_ payload: Data?) {
        guard let payload else { return }
        reported = true
        let map = KeyboardLayoutMap(payload: payload)
        if map != latest { latest = map }
    }

    func ended() {
        reported = false
        latest = nil
    }

    private func follow() {
        let map = enabled ? latest : nil
        guard map != active else { return }
        active = map
        if let input { follow(on: input) }
    }

    func drive(_ input: InputManager, unavailable: @escaping @MainActor () -> Void) {
        self.input = input
        follow(on: input)
        input.onUnavailableShortcut = unavailable
    }

    private func follow(on input: InputManager) {
        input.layoutKey = active.map { map in { map.chord($0, modifiers: $1) } }
        input.layoutTypingKey = active.map { map in { map.typing($0, text: $1, shift: $2) } }
    }
}

#if os(iOS)
extension ViewerKeyboardLayout {
    func use(_ companion: ViewerCompanion, input: InputManager) {
        companion.onFeature(MacKeyboardLayout.feature) { [weak self] payload in self?.receive(payload) }
        drive(input) { [weak companion] in
            companion?.show(String(localized: "That shortcut isn’t available on the Mac’s keyboard layout."))
        }
    }
}
#endif
