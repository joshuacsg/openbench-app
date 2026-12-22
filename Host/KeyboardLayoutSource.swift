import Carbon
import Foundation

/// Tells a paired viewer which characters this Mac's keys type. It only reads
/// the current layout and never selects one.
@MainActor
final class KeyboardLayoutSource: HostFeature {
    static let name = MacKeyboardLayout.feature
    static let worksInViewOnly = true

    typealias Read = @MainActor () -> MacKeyboardLayout
    /// Starts watching for changes and returns how to stop.
    typealias Observe = @MainActor (@escaping @MainActor () -> Void) -> () -> Void

    private let read: Read
    private let observe: Observe
    private var send: ((MacKeyboardLayout) -> Void)?
    private var stopObserving: (() -> Void)?
    private var last: MacKeyboardLayout?

    init(read: @escaping Read = KeyboardLayoutSource.current, observe: @escaping Observe = KeyboardLayoutSource.changes) {
        (self.read, self.observe) = (read, observe)
    }

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ send: @escaping (MacKeyboardLayout) -> Void) {
        detached()
        self.send = send
        stopObserving = observe { [weak self] in self?.update() }
        update()
    }

    func receive(_ payload: Data) {}

    func detached() {
        stopObserving?()
        stopObserving = nil
        send = nil
        last = nil
    }

    private func update() {
        guard let send else { return }
        let layout = read()
        guard layout != last else { return }
        last = layout
        send(layout)
    }

    // MARK: Text Input Sources

    /// Under an input method such as Japanese this is the layout it types with.
    static func current() -> MacKeyboardLayout {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return MacKeyboardLayout(id: "", name: "", inputMethod: false, keys: [])
        }
        let selected = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        return layout(of: source, inputMethod: selected.map(isInputMethod) ?? false)
    }

    static func isInputMethod(_ source: TISInputSource) -> Bool {
        let types = [kTISTypeKeyboardInputMode, kTISTypeKeyboardInputMethodModeEnabled,
                     kTISTypeKeyboardInputMethodWithoutModes].compactMap { $0 as String? }
        return (property(source, kTISPropertyInputSourceType) as? String).map(types.contains) ?? false
    }

    static func layout(of source: TISInputSource, inputMethod: Bool = false) -> MacKeyboardLayout {
        let id = property(source, kTISPropertyInputSourceID) as? String ?? ""
        let name = property(source, kTISPropertyLocalizedName) as? String ?? id
        let data = property(source, kTISPropertyUnicodeKeyLayoutData) as? Data
        return MacKeyboardLayout(id: id, name: name, inputMethod: inputMethod, keys: data.map(keys) ?? [])
    }

    private static func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        TISGetInputSourceProperty(source, key).map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
    }

    private static func keys(_ layout: Data) -> [MacKeyboardLayout.Key] {
        (UInt16(0)...50).compactMap { code in
            let plain = character(code, modifiers: 0, layout: layout)
            let shifted = character(code, modifiers: shiftKey, layout: layout)
            let command = character(code, modifiers: cmdKey, layout: layout)
            guard !(plain + shifted + command).isEmpty else { return nil }
            return MacKeyboardLayout.Key(
                code: code, plain: plain, shifted: shifted, command: command,
                commandShifted: character(code, modifiers: cmdKey | shiftKey, layout: layout),
                control: control(translate(code, modifiers: controlKey, layout: layout)))
        }
    }

    /// Empty for a dead key and for Return, Tab and other control characters.
    static func character(_ code: UInt16, modifiers: Int, layout: Data) -> String {
        let text = translate(code, modifiers: modifiers, layout: layout)
        return text.unicodeScalars.contains { $0.properties.generalCategory == .control } ? "" : text
    }

    /// ^A to ^Z become a to z, and ^[ to ^_ those five symbols.
    static func control(_ text: String) -> String {
        guard text.unicodeScalars.count == 1, let value = text.unicodeScalars.first?.value,
              (1...31).contains(value), let letter = UnicodeScalar(value + 64) else { return text }
        return String(letter).lowercased()
    }

    static func translate(_ code: UInt16, modifiers: Int, layout: Data) -> String {
        layout.withUnsafeBytes { raw in
            guard let table = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return "" }
            var dead: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(table, code, UInt16(kUCKeyActionDown), UInt32(modifiers >> 8) & 0xFF,
                                        UInt32(LMGetKbdType()), 0, &dead, characters.count, &length, &characters)
            guard status == noErr, dead == 0, length > 0 else { return "" }
            return String(utf16CodeUnits: characters, count: length)
        }
    }

    static func changes(_ changed: @escaping @MainActor () -> Void) -> () -> Void {
        let center = DistributedNotificationCenter.default()
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changed() }
        }
        return { center.removeObserver(token) }
    }
}
