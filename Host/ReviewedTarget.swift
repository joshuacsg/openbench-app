import AppKit
import ApplicationServices

/// The live side of reviewed typing. MacCommands decides which apps, windows
/// and fields are eligible. This adds only the comparison and the key events.
@MainActor
struct ReviewedTarget {
    private let place: MacCommands.Target
    private let document: String?

    static func bind(_ commands: MacCommands) -> Result<ReviewedInputFeature<Self>.Bound, ReviewedInputError> {
        let ax = MacAX(milliseconds: 160)
        do {
            let place = try commands.target(ax)
            guard place.textFocused else { return .failure(.init(refusal: .unsupported)) }
            let title = try ax.optionalString(place.window, kAXTitleAttribute) ?? ""
            let document = try ax.optionalString(place.window, kAXDocumentAttribute)
            return .success((Self(place: place, document: document), place.app.localizedName ?? place.bundleID, title))
        } catch MacCommands.Failure.permission {
            return .failure(.init(refusal: .permission))
        } catch MacCommands.Failure.secure {
            return .failure(.init(refusal: .secure))
        } catch {
            return .failure(.init(refusal: .unsupported))
        }
    }

    /// Titles are ignored on purpose. A terminal changes its title constantly.
    func refusal(_ commands: MacCommands) -> ReviewedInput.Refusal? {
        guard !place.app.isTerminated else { return .targetLost }
        // A busy app can miss one 25 ms reply. Look once more before giving up.
        for _ in 0..<2 {
            let ax = MacAX(milliseconds: 100)
            do {
                let current = try commands.target(ax)
                guard current.app == place.app else { return .changed }
                guard CFEqual(current.window, place.window) else { return windowIsGone ? .targetLost : .changed }
                guard CFEqual(current.focus, place.focus), current.textFocused else { return .changed }
                return nil
            } catch MacCommands.Failure.permission {
                return .permission
            } catch MacCommands.Failure.secure {
                return .secure
            } catch {
                guard !place.app.isTerminated else { return .targetLost }
                guard place.app.isActive else { return .changed }
                if windowIsGone { return .targetLost }
            }
        }
        return .unverified
    }

    /// Only for the start of a draft. A terminal's document is its working
    /// directory and a browser's is the page address, so the text can change it.
    func documentRefusal() -> ReviewedInput.Refusal? {
        guard let document else { return nil }
        for _ in 0..<2 {
            do {
                let current = try MacAX(milliseconds: 100).optionalString(place.window, kAXDocumentAttribute)
                return current == document ? nil : .changed
            } catch { continue }
        }
        return .unverified
    }

    private var windowIsGone: Bool {
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(place.window, kAXRoleAttribute as CFString, &role) == .invalidUIElement
    }

    func post(_ text: String) -> Bool { deliver(Self.events(for: text)) }

    func pressReturn() -> Bool { deliver(Self.events(for: "\n")) }

    /// Post to the process, because the HID tap would follow a sudden app switch.
    private func deliver(_ events: [CGEvent]?) -> Bool {
        guard let events else { return false }
        for event in events { event.postToPid(place.app.processIdentifier) }
        return true
    }

    /// Key down and key up. Built together, so a failure can't leave a key held.
    static func events(for text: String) -> [CGEvent]? {
        let key: CGKeyCode = text == "\n" ? 36 : text == "\t" ? 48 : 0
        let units = Array(text.utf16)
        // Private, so a modifier held on the Mac doesn't turn text into a shortcut.
        let source = CGEventSource(stateID: .privateState)
        var events: [CGEvent] = []
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { return nil }
            event.flags = []
            if key == 0 { event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
            events.append(event)
        }
        return events
    }
}

extension ReviewedInputFeature where Target == ReviewedTarget {
    static func live(_ companion: HostCompanion) -> ReviewedInputFeature<ReviewedTarget> {
        let commands = MacCommands()
        let typer = ReviewedTyper<ReviewedTarget>(
            check: { $0.refusal(commands) }, post: { $1.post($0) }, pressReturn: { $0.pressReturn() },
            checkStart: { $0.documentRefusal() })
        let feature = ReviewedInputFeature<ReviewedTarget>(typer: typer) { ReviewedTarget.bind(commands) }
        feature.clear(whenRevoked: companion.$enabled)
        return feature
    }
}
