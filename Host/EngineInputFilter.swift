import CoreGraphics
import Foundation

/// A mouse, scroll or key event, reduced to what the filter decides on.
struct EngineEvent {
    enum Kind: Equatable {
        case press(button: Int64), release(button: Int64), drag, scroll
        case keyDown(code: Int64, text: String), keyUp(code: Int64), flags
    }
    var kind: Kind
    var sourcePID: Int64
    var location: CGPoint = .zero
}

/// What the remote check learns from the filter.
enum EngineInput: Equatable {
    case press(CGPoint)
    case text(String)
    case deleteBackward
    /// A press without a process ID. It may be the Mac's own mouse, or macOS may
    /// not label the engine's events. Either way it proves nothing.
    case unattributedPress(CGPoint)
    case disabled
}

/// Consumes every button, scroll and key event from one process and passes all
/// others untouched.
struct EngineInputGate {
    let engine: Int64
    private var claimedButtons = Set<Int64>()
    private var claimedKeys = Set<Int64>()
    private var held = Set<Int64>()

    init(engine: pid_t) { self.engine = Int64(engine) }

    /// Buttons whose press was consumed and whose release has not arrived yet.
    var pendingReleases: Bool { !held.isEmpty }

    mutating func decide(_ event: EngineEvent) -> (consume: Bool, input: EngineInput?) {
        guard engine > 0, event.sourcePID == engine else {
            if event.sourcePID == 0, case .press = event.kind { return (false, .unattributedPress(event.location)) }
            return (false, nil)
        }
        switch event.kind {
        case .press(let button):
            claimedButtons.insert(button)
            held.insert(button)
            return (true, button == 0 ? .press(event.location) : nil)
        case .release(let button):
            held.remove(button)
            // A button pressed before the filter started is still down for the
            // app that received it. Let that release through.
            return (claimedButtons.contains(button), nil)
        case .keyDown(let code, let text):
            claimedKeys.insert(code)
            if code == 51 { return (true, .deleteBackward) }
            let typed = text.filter { !$0.isNewline && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
            return (true, typed.isEmpty ? nil : .text(typed))
        case .keyUp(let code):
            return (claimedKeys.contains(code), nil)
        case .drag, .scroll:
            return (true, nil)
        case .flags:
            // Modifier edges carry no press or release. Dropping one could leave
            // Command held in the focused app, and alone it does nothing.
            return (false, nil)
        }
    }
}

@MainActor
protocol EngineInputFiltering: AnyObject {
    /// False as soon as macOS disables the filter.
    var isRunning: Bool { get }
    func start(engine: pid_t, onInput: @escaping (EngineInput) -> Void) -> Bool
    /// Stops reporting now, and keeps consuming until late releases have passed.
    func finish()
}

/// An active filter in the login session. The engine posts mouse and key events
/// at the HID tap, which is upstream, and scrolling at the session tap itself.
@MainActor
final class EngineInputFilter: EngineInputFiltering {
    private var gate = EngineInputGate(engine: 0)
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var onInput: ((EngineInput) -> Void)?
    private var closing: Task<Void, Never>?

    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func start(engine: pid_t, onInput: @escaping (EngineInput) -> Void) -> Bool {
        tearDown()
        guard engine > 0 else { return false }
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                    .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                    .otherMouseDown, .otherMouseUp, .otherMouseDragged,
                                    .scrollWheel, .keyDown, .keyUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            // The source runs on the main run loop.
            let consumed = MainActor.assumeIsolated {
                Unmanaged<EngineInputFilter>.fromOpaque(context).takeUnretainedValue().handle(type, event)
            }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let loop = CFMachPortCreateRunLoopSource(nil, port, 0) else { return false }
        gate = EngineInputGate(engine: engine)
        self.onInput = onInput
        tap = port
        source = loop
        CFRunLoopAddSource(CFRunLoopGetMain(), loop, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard isRunning else { tearDown(); return false }
        return true
    }

    func finish() {
        onInput = nil
        guard tap != nil, closing == nil else { return }
        closing = Task { [weak self] in
            // The viewer repeats a release for a short while after the press.
            for _ in 0..<8 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                if !self.isRunning { break }
                if !self.gate.pendingReleases { break }
            }
            self?.tearDown()
        }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Never switch it back on: events have already gone past it.
            let report = onInput
            tearDown()
            report?(.disabled)
            return false
        }
        guard let reduced = EngineEvent(type, event) else { return false }
        let decision = gate.decide(reduced)
        if let input = decision.input { onInput?(input) }
        return decision.consume
    }

    private func tearDown() {
        closing?.cancel()
        closing = nil
        onInput = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    isolated deinit { tearDown() }
}

extension EngineEvent {
    init?(_ type: CGEventType, _ event: CGEvent) {
        let button = event.getIntegerValueField(.mouseEventButtonNumber)
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .press(button: button)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .release(button: button)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .drag
        case .scrollWheel: kind = .scroll
        case .keyDown:
            var length = 0
            var characters = [UniChar](repeating: 0, count: 32)
            event.keyboardGetUnicodeString(maxStringLength: characters.count, actualStringLength: &length,
                                           unicodeString: &characters)
            kind = .keyDown(code: code, text: String(utf16CodeUnits: characters, count: min(length, characters.count)))
        case .keyUp: kind = .keyUp(code: code)
        case .flagsChanged: kind = .flags
        default: return nil
        }
        sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        location = event.location
    }
}
