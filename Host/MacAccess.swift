import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

/// An immutable reference. Accessibility calls may come from any thread.
struct MacElement: Equatable, @unchecked Sendable {
    let ref: AXUIElement
    static func == (a: Self, b: Self) -> Bool { CFEqual(a.ref, b.ref) }
}

/// The app and window a request was checked against. Compare it with a fresh
/// one before acting.
struct MacPlace: Equatable, Sendable {
    let app: NSRunningApplication
    let bundleID: String
    let window: MacElement
    var pid: pid_t { app.processIdentifier }

    /// Cheap enough to be the last check before an action.
    @MainActor var isFront: Bool {
        !app.isTerminated && app.isActive && !IsSecureEventInputEnabled()
            && NSWorkspace.shared.frontmostApplication == app
    }
}

extension MacCommands {
    /// Same app, window, sheet and secure field rules as the fixed commands.
    func place() -> MacPlace? {
        guard let target = try? target(MacAX(milliseconds: 60)) else { return nil }
        return MacPlace(app: target.app, bundleID: target.bundleID, window: MacElement(ref: target.window))
    }
}

enum MacPress { case done, refused, unconfirmed }

extension MacAX {
    var expired: Bool { (try? checkTime()) == nil }

    /// Several attributes in one message. An unsupported or empty one is nil.
    func values(_ node: AXUIElement, _ keys: [String]) throws -> [CFTypeRef?] {
        try checkTime()
        var array: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &array) == .success,
              let values = array as? [AnyObject], values.count == keys.count else {
            throw MacCommands.Failure.unavailable
        }
        return values.map { value in
            if CFGetTypeID(value) == CFNullGetTypeID() { return nil }
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return value
        }
    }

    /// Nil when there are more than `limit`.
    func bounded(_ node: AXUIElement, limit: Int) throws -> [AXUIElement]? {
        try checkTime()
        var count = 0
        switch AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count) {
        case .success: return count > limit ? nil : try children(node, limit: limit)
        case .attributeUnsupported, .noValue: return []
        default: throw MacCommands.Failure.unavailable
        }
    }

    func firstChildren(_ node: AXUIElement, limit: Int) throws -> (nodes: [AXUIElement], more: Bool) {
        try checkTime()
        var array: CFArray?
        switch AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, limit + 1, &array) {
        case .success:
            let nodes = try (array as? [AnyObject] ?? []).map(checked)
            return (Array(nodes.prefix(limit)), nodes.count > limit)
        // An empty array has no value at index 0.
        case .attributeUnsupported, .noValue, .illegalArgument: return ([], false)
        default: throw MacCommands.Failure.unavailable
        }
    }

    /// Never call this twice for one request. A timeout can follow a press
    /// that worked.
    func press(_ node: AXUIElement) -> MacPress {
        // Opening a window or a dialog takes longer than reading a title.
        AXUIElementSetMessagingTimeout(node, 0.15)
        switch AXUIElementPerformAction(node, kAXPressAction as CFString) {
        case .success: return .done
        case .actionUnsupported, .invalidUIElement, .apiDisabled, .notImplemented, .illegalArgument: return .refused
        default: return .unconfirmed
        }
    }
}

/// Long walks wait on another app. Keep them in order and off the main thread
/// so that shared audio and the menu bar stay responsive.
final class MacWalk: Sendable {
    private static let queue = DispatchQueue(label: "com.joshiee.fastport.accessibility", qos: .userInitiated)
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    var cancelled: Bool { stopped.withLock { $0 } }
    func cancel() { stopped.withLock { $0 = true } }

    func run<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            Self.queue.async { continuation.resume(returning: work()) }
        }
    }
}

/// Consent that the Mac owner gives in the menu bar. Off until they do.
@MainActor
final class HostOption: ObservableObject {
    static let menuSearch = HostOption("host.menuSearch.enabled.v1")
    static let nearbyControls = HostOption("host.nearbyControls.enabled.v1")

    private let key: String
    private let defaults: UserDefaults
    var onChange: (() -> Void)?

    @Published var isOn: Bool {
        didSet {
            guard isOn != oldValue else { return }
            defaults.set(isOn, forKey: key)
            onChange?()
        }
    }

    init(_ key: String, defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
        isOn = defaults.bool(forKey: key)
    }
}
