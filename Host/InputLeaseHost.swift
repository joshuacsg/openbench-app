import CoreGraphics
import Foundation

/// The Mac's real buttons and keys, or a test's.
@MainActor
struct HeldInput {
    var isButtonDown: (UInt8) -> Bool
    var isKeyDown: (CGKeyCode) -> Bool
    var releaseButton: (UInt8) -> Void
    var releaseKey: (CGKeyCode) -> Void

    static let system = HeldInput(
        isButtonDown: { button in
            CGMouseButton(rawValue: UInt32(button)).map {
                CGEventSource.buttonState(.combinedSessionState, button: $0)
            } ?? false
        },
        isKeyDown: { CGEventSource.keyState(.combinedSessionState, key: $0) },
        releaseButton: { button in
            buttonUp(button, at: CGEvent(source: nil)?.location ?? .zero)?.post(tap: .cghidEventTap)
        },
        releaseKey: { keyUp($0)?.post(tap: .cghidEventTap) })

    static func buttonUp(_ button: UInt8, at position: CGPoint) -> CGEvent? {
        guard let which = CGMouseButton(rawValue: UInt32(button)) else { return nil }
        let type: CGEventType = switch which {
        case .left: .leftMouseUp
        case .right: .rightMouseUp
        default: .otherMouseUp
        }
        return CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: which)
    }

    static func keyUp(_ code: CGKeyCode) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        event?.flags = []
        return event
    }
}

/// Lets go of what a vanished viewer left held. The stream's own releases
/// cannot arrive when both paths are dead, and flux-host drops a leaving
/// viewer without posting them.
@MainActor
final class InputLeaseHost: HostFeature {
    static let name = InputLease.feature
    private let input: HeldInput
    private let lifetime: Duration
    private let grace: Duration
    private var buttons: [UInt8] = []
    private var keys: [CGKeyCode] = []
    private var expiry: Task<Void, Never>?
    /// Left the lease a moment ago. The stream should release these itself.
    private var leavingButtons: [UInt8: UUID] = [:]
    private var leavingKeys: [CGKeyCode: UUID] = [:]

    init(input: HeldInput? = nil, lifetime: Duration = InputLease.lifetime, grace: Duration = InputLease.grace) {
        self.input = input ?? .system
        self.lifetime = lifetime
        self.grace = grace
    }

    func attached(_ reply: HostFeatureReply) {}

    func receive(_ payload: Data) {
        guard let lease = try? JSONDecoder().decode(InputLease.self, from: payload),
              lease.buttons.count <= 3, lease.keys.count <= 16 else { return }
        expiry?.cancel()
        expiry = nil
        let oldButtons = buttons, oldKeys = keys
        buttons = lease.buttons.filter { $0 <= 2 }
        keys = lease.keys.compactMap(Self.keyCode)
        for button in buttons { leavingButtons[button] = nil }
        for key in keys { leavingKeys[key] = nil }
        watch(oldButtons.filter { !buttons.contains($0) }, oldKeys.filter { !keys.contains($0) })
        guard !buttons.isEmpty || !keys.isEmpty else { return }
        let lifetime = lifetime
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: lifetime) } catch { return }
            self?.release()
        }
    }

    func detached() {
        buttons += leavingButtons.keys.filter { !buttons.contains($0) }
        keys += leavingKeys.keys.filter { !keys.contains($0) }
        leavingButtons = [:]
        leavingKeys = [:]
        release()
    }

    /// The engine has let go of all of it. Anything down from now on is the
    /// owner's own hand.
    func controlBlocked() {
        expiry?.cancel()
        expiry = nil
        buttons = []
        keys = []
        leavingButtons = [:]
        leavingKeys = [:]
    }

    /// The viewer let go, but its release travels on the stream and may be
    /// lost there while this link lives on. Look again after a moment.
    private func watch(_ goneButtons: [UInt8], _ goneKeys: [CGKeyCode]) {
        guard !goneButtons.isEmpty || !goneKeys.isEmpty else { return }
        let id = UUID()
        for button in goneButtons { leavingButtons[button] = id }
        for key in goneKeys { leavingKeys[key] = id }
        let grace = grace
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard let self else { return }
            // Pressed again and listed again, or the viewer left: not ours now.
            let lateButtons = goneButtons.filter { self.leavingButtons[$0] == id }
            let lateKeys = goneKeys.filter { self.leavingKeys[$0] == id }
            for button in lateButtons { self.leavingButtons[button] = nil }
            for key in lateKeys { self.leavingKeys[key] = nil }
            self.letGo(lateButtons, lateKeys)
        }
    }

    private func release() {
        expiry?.cancel()
        expiry = nil
        let heldButtons = buttons, heldKeys = keys
        buttons = []
        keys = []
        letGo(heldButtons, heldKeys)
    }

    /// Buttons first and modifiers last, so an Option drag still ends as one.
    private func letGo(_ heldButtons: [UInt8], _ heldKeys: [CGKeyCode]) {
        for button in heldButtons where input.isButtonDown(button) { input.releaseButton(button) }
        let modifiers = Set(["Shift", "Control", "Alt", "Meta"].compactMap(Self.keyCode))
        for key in heldKeys.filter({ !modifiers.contains($0) }) + heldKeys.filter(modifiers.contains)
        where input.isKeyDown(key) {
            input.releaseKey(key)
        }
    }

    /// The names the viewers send and the US key codes flux-host presses for them.
    static func keyCode(_ name: String) -> CGKeyCode? {
        if let code = named[name] { return code }
        guard name.count == 1 else { return nil }
        return characters[name.lowercased()]
    }

    private static let named: [String: CGKeyCode] = [
        "Enter": 36, "Return": 36, "Tab": 48, "Space": 49, "Backspace": 51, "Escape": 53, "Delete": 117,
        "Home": 115, "End": 119, "PageUp": 116, "PageDown": 121,
        "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
        "Shift": 56, "Control": 59, "Alt": 58, "Option": 58, "Meta": 55, "Command": 55,
        "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98, "F8": 100,
        "F9": 101, "F10": 109, "F11": 103, "F12": 111
    ]

    private static let characters: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38,
        "k": 40, "n": 45, "m": 46, "1": 18, "!": 18, "2": 19, "@": 19, "3": 20, "#": 20, "4": 21, "$": 21,
        "6": 22, "^": 22, "5": 23, "%": 23, "=": 24, "+": 24, "9": 25, "(": 25, "7": 26, "&": 26, "-": 27,
        "_": 27, "8": 28, "*": 28, "0": 29, ")": 29, "]": 30, "}": 30, "[": 33, "{": 33, "'": 39, "\"": 39,
        ";": 41, ":": 41, "\\": 42, "|": 42, ",": 43, "<": 43, "/": 44, "?": 44, ".": 47, ">": 47,
        "`": 50, "~": 50, " ": 49
    ]
}
