import AppKit
import ApplicationServices

struct ControlFacts: Equatable, Sendable {
    let role: String
    let subrole: String?
    let name: String?
    let enabled: Bool
    let protected: Bool
    /// Global points from the top left of the primary display.
    let frame: CGRect?

    var kind: NearbyControlsMessage.Kind? {
        guard subrole != kAXSecureTextFieldSubrole else { return nil }
        switch role {
        case kAXButtonRole: return subrole == "AXTabButton" ? .tab : .button
        case kAXCheckBoxRole: return .checkbox
        case kAXRadioButtonRole: return subrole == "AXTabButton" ? .tab : .radio
        case kAXPopUpButtonRole: return .popUp
        case kAXMenuButtonRole: return .menuButton
        case "AXLink": return .link
        default: return nil
        }
    }

    /// Same control in the same place. A press must not land on a neighbour.
    func matches(_ other: Self) -> Bool {
        guard role == other.role, subrole == other.subrole, name == other.name,
              enabled, !protected, let frame, let old = other.frame else { return false }
        return abs(frame.minX - old.minX) <= 1 && abs(frame.minY - old.minY) <= 1
            && abs(frame.maxX - old.maxX) <= 1 && abs(frame.maxY - old.maxY) <= 1
    }
}

/// Generic so synthetic trees exercise the same lookup as live windows.
struct ControlFinder<Node> {
    static var radius: CGFloat { 60 }
    static var maximumNodes: Int { 300 }

    struct Control {
        let node: Node
        let name: String
        let kind: NearbyControlsMessage.Kind
        let facts: ControlFacts
        let frame: CGRect
    }

    struct Found {
        var controls: [Control] = []
        var unlisted = 0
        var truncated = false
    }

    let facts: (Node) throws -> ControlFacts
    /// Nil at the window, which is the last useful ancestor.
    let parent: (Node) throws -> Node?
    /// At most the given number, and whether there were more.
    let children: (Node, Int) throws -> (nodes: [Node], more: Bool)
    let pressable: (Node) throws -> Bool
    let same: (Node, Node) -> Bool
    /// The front control at a point. Nil when another app or window covers it.
    let hit: (CGPoint) throws -> Node?
    var expired: () -> Bool = { false }

    static func usable(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              name.utf8.count <= 60, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    static func distance(_ point: CGPoint, _ frame: CGRect) -> CGFloat {
        hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY))
    }

    /// Nil when nothing at the point belongs to the checked window.
    func find(near point: CGPoint) throws -> Found? {
        guard var root = try hit(point) else { return nil }
        let area = CGRect(x: point.x, y: point.y, width: 0, height: 0).insetBy(dx: -Self.radius, dy: -Self.radius)
        // Go up at least once. A picture or a label can fill the area and still
        // have buttons lying over it as siblings.
        var whole = false
        for _ in 0..<4 where !whole {
            guard let next = try parent(root) else { whole = true; break }
            root = next
            whole = try facts(root).frame?.contains(area) == true
        }
        // Neighbours outside a deeply nested row are never visited, so say so.
        var found = Found()
        found.truncated = try !whole && parent(root) != nil
        var remaining = Self.maximumNodes
        var queue = [root]
        var next = 0
        while next < queue.count {
            guard remaining > 0, !expired() else { found.truncated = true; break }
            let node = queue[next]
            next += 1
            remaining -= 1
            // Part of the window is unknown when a read fails.
            guard let facts = try? facts(node) else { found.truncated = true; continue }
            guard let frame = facts.frame, !facts.protected,
                  Self.distance(point, frame) <= Self.radius else { continue }
            if let kind = facts.kind, (try? pressable(node)) == true {
                guard facts.enabled else { continue }
                if let name = Self.usable(facts.name) {
                    found.controls.append(Control(node: node, name: name, kind: kind, facts: facts, frame: frame))
                } else { found.unlisted += 1 }
                continue
            }
            guard let inside = try? children(node, remaining) else { found.truncated = true; continue }
            queue += inside.nodes
            if inside.more { found.truncated = true }
        }
        found.controls.sort {
            let a = Self.distance(point, $0.frame), b = Self.distance(point, $1.frame)
            if a != b { return a < b }
            return hypot($0.frame.midX - point.x, $0.frame.midY - point.y)
                < hypot($1.frame.midX - point.x, $1.frame.midY - point.y)
        }
        if found.controls.count > NearbyControlsMessage.maximumItems {
            found.controls.removeSubrange(NearbyControlsMessage.maximumItems...)
            found.truncated = true
        }
        return found
    }

    /// First half of a press: the control is unchanged and still on top. The
    /// hit test can wait on whatever app covers it, so keep this off the main
    /// thread.
    func reachable(_ node: Node, was old: ControlFacts) throws -> Bool {
        guard let now = try? facts(node), now.matches(old), let frame = now.frame,
              (try? pressable(node)) == true else { return false }
        return try covers(node, at: CGPoint(x: frame.midX, y: frame.midY))
    }

    /// Second half: check the app and window, read the control once more, then
    /// press once.
    func press(_ node: Node, was old: ControlFacts, current: () -> Bool,
               perform: (Node) -> MacPress) throws -> NearbyControlsMessage.Outcome {
        guard current() else { return .expired }
        guard let last = try? facts(node), last.matches(old) else { return .changed }
        switch perform(node) {
        case .done: return .done
        case .refused: return .changed
        case .unconfirmed: return .unconfirmed
        }
    }

    private func covers(_ node: Node, at point: CGPoint) throws -> Bool {
        guard var top = try hit(point) else { return false }
        for _ in 0..<8 {
            if same(top, node) { return true }
            guard let next = try parent(top) else { return false }
            top = next
        }
        return false
    }
}

/// Lists a few named controls near one point and presses the chosen one. Names
/// leave the Mac only in that list, and are forgotten here after 30 seconds.
@MainActor
final class NearbyControls: HostFeature {
    static let name = NearbyControlsMessage.feature

    struct Control: Sendable {
        let element: MacElement
        let name: String
        let kind: NearbyControlsMessage.Kind
        let facts: ControlFacts
        let frame: CGRect
    }

    struct Found: Sendable {
        var controls: [Control]
        var unlisted: Int
        var truncated: Bool
    }

    /// The Mac behind a seam, so tests can change it between any two steps.
    struct Access {
        var trusted: () -> Bool
        var place: () -> MacPlace?
        var display: (UInt32) -> CGRect?
        var pointer: () -> CGPoint?
        var find: @Sendable (MacPlace, CGPoint, MacWalk) -> Found?
        var press: (MacPlace, Control, MacWalk) async -> NearbyControlsMessage.Outcome
    }

    private struct Listing {
        let place: MacPlace
        let expires: ContinuousClock.Instant
        let controls: [UUID: Control]
    }

    private let access: Access
    private let option: HostOption
    private let now: () -> ContinuousClock.Instant
    private var send: ((NearbyControlsMessage.Reply) -> Void)?
    private var walk: MacWalk?
    private var listing: Listing?
    private var forgetting: Task<Void, Never>?

    init(access: Access? = nil, option: HostOption? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.access = access ?? .live
        self.option = option ?? .nearbyControls
        self.now = now
        self.option.onChange = { [weak self] in self?.optionChanged() }
    }

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ send: @escaping (NearbyControlsMessage.Reply) -> Void) {
        self.send = send
        optionChanged()
    }

    func detached() {
        send = nil
        forget()
    }

    /// A press may still be waiting for its last check.
    func controlBlocked() { forget() }

    func pairingEnded() { option.isOn = false }

    private func optionChanged() {
        if !option.isOn { forget() }
        send?(.offered(option.isOn))
    }

    private func forget() {
        walk?.cancel()
        walk = nil
        forgetting?.cancel()
        listing = nil
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(NearbyControlsMessage.Request.self, from: payload) else { return }
        switch request {
        case .find(let id, let displayID, let x, let y):
            Task { await find(id, displayID, x, y) }
        case .press(let id, let token):
            Task { await press(id, token) }
        }
    }

    private func find(_ id: UUID, _ displayID: UInt32, _ x: Double?, _ y: Double?) async {
        forget()
        guard option.isOn, access.trusted(), let display = access.display(displayID),
              display.width > 0, display.height > 0, let place = access.place() else {
            send?(.unavailable(id: id))
            return
        }
        let point: CGPoint
        if let x, let y {
            guard (0...1).contains(x), (0...1).contains(y) else { return }
            point = CGPoint(x: display.minX + x * display.width, y: display.minY + y * display.height)
        } else {
            guard let pointer = access.pointer(), display.contains(pointer) else {
                send?(.pointerElsewhere(id: id))
                return
            }
            point = pointer
        }
        let walk = MacWalk()
        self.walk = walk
        let find = access.find
        let found = await walk.run { walk.cancelled ? nil : find(place, point, walk) }
        guard !walk.cancelled, self.walk === walk else { return }
        self.walk = nil
        guard let found, access.place() == place else {
            send?(.unavailable(id: id))
            return
        }
        var controls: [UUID: Control] = [:]
        let items = found.controls.map { control in
            let token = UUID()
            controls[token] = control
            let frame = control.frame
            return NearbyControlsMessage.Item(token: token, name: control.name, kind: control.kind,
                                              x: (frame.minX - display.minX) / display.width,
                                              y: (frame.minY - display.minY) / display.height,
                                              w: frame.width / display.width, h: frame.height / display.height)
        }
        // Long enough to hear nine rows. The press checks everything again.
        listing = Listing(place: place, expires: now().advanced(by: .seconds(30)), controls: controls)
        forgetting = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.listing = nil
        }
        send?(.found(id: id, items: items, unlisted: found.unlisted, truncated: found.truncated))
    }

    /// Any press ends the whole list, whatever its outcome.
    private func press(_ id: UUID, _ token: UUID) async {
        let listing = listing
        forget()
        guard option.isOn, access.trusted() else {
            send?(.pressed(id: id, outcome: .unavailable))
            return
        }
        guard let listing, now() < listing.expires, let control = listing.controls[token] else {
            send?(.pressed(id: id, outcome: .expired))
            return
        }
        // Cancelled by a detach, a new lookup, View only or the option turned off.
        let walk = MacWalk()
        self.walk = walk
        let outcome = await access.press(listing.place, control, walk)
        if self.walk === walk { self.walk = nil }
        send?(.pressed(id: id, outcome: outcome))
    }
}

extension NearbyControls.Access {
    @MainActor static var live: Self {
        let commands = MacCommands()
        return Self(trusted: { AXIsProcessTrusted() }, place: { commands.place() }, display: { id in
            // Global points from the top left, like Accessibility.
            CGDisplayIsActive(id) != 0 ? CGDisplayBounds(id) : nil
        }, pointer: { CGEvent(source: nil)?.location }, find: { place, point, walk in
            let ax = MacAX(milliseconds: 400, messageTimeout: 0.2)
            guard let finder = try? ax.controls(pid: place.pid, window: place.window,
                                                expired: { walk.cancelled || ax.expired }) else { return nil }
            return (try? finder.find(near: point))?.map(NearbyControls.Found.init)
        }, press: { place, control, walk in
            guard commands.place() == place else { return .expired }
            let reachable = await walk.run { () -> Bool? in
                let ax = MacAX(milliseconds: 400, messageTimeout: 0.1)
                guard let finder = try? ax.controls(pid: place.pid, window: place.window) else { return nil }
                // Gives this element the shorter timeout. It still has the one from the walk.
                return try? finder.reachable(ax.checked(control.element.ref), was: control.facts)
            }
            guard !walk.cancelled else { return .expired }
            guard let reachable else { return .unavailable }
            guard reachable else { return .changed }
            let ax = MacAX(milliseconds: 200, messageTimeout: 0.05)
            do {
                let finder = try ax.controls(pid: place.pid, window: place.window)
                return try finder.press(ax.checked(control.element.ref), was: control.facts,
                                        current: { commands.place() == place },
                                        perform: { place.isFront ? ax.press($0) : .refused })
            } catch { return .unavailable }
        })
    }
}

extension NearbyControls.Found {
    init(_ found: ControlFinder<AXUIElement>.Found) {
        self.init(controls: found.controls.map {
            .init(element: MacElement(ref: $0.node), name: $0.name, kind: $0.kind, facts: $0.facts, frame: $0.frame)
        }, unlisted: found.unlisted, truncated: found.truncated)
    }
}

extension MacAX {
    /// The hit test asks the whole system, so a control behind another app's
    /// window is never found.
    func controls(pid: pid_t, window: MacElement,
                  expired: @escaping () -> Bool = { false }) throws -> ControlFinder<AXUIElement> {
        _ = try application(pid: pid)
        // Never set a timeout on this one. It would apply to the whole process.
        let system = AXUIElementCreateSystemWide()
        return ControlFinder(facts: { node in
            // Never ask for AXValue. It can hold what a person typed.
            let values = try self.values(node, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                                kAXDescriptionAttribute, kAXEnabledAttribute, kAXPositionAttribute,
                                                kAXSizeAttribute,
                                                NSAccessibility.Attribute.containsProtectedContent.rawValue])
            guard let role = values[0] as? String else { throw MacCommands.Failure.unavailable }
            var origin = CGPoint.zero, size = CGSize.zero
            var frame: CGRect?
            if let point = values[5], let area = values[6], CFGetTypeID(point) == AXValueGetTypeID(),
               CFGetTypeID(area) == AXValueGetTypeID(), AXValueGetValue(point as! AXValue, .cgPoint, &origin),
               AXValueGetValue(area as! AXValue, .cgSize, &size), size.width > 0, size.height > 0,
               origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite {
                frame = CGRect(origin: origin, size: size)
            }
            let title = values[2] as? String
            return ControlFacts(role: role, subrole: values[1] as? String,
                                name: title?.isEmpty == false ? title : values[3] as? String,
                                enabled: values[4] as? Bool == true, protected: values[7] as? Bool == true,
                                frame: frame)
        }, parent: { node in
            guard MacElement(ref: node) != window else { return nil }
            return try self.element(node, kAXParentAttribute)
        }, children: { try self.firstChildren($0, limit: $1) }, pressable: { node in
            try self.checkTime()
            var names: CFArray?
            guard AXUIElementCopyActionNames(node, &names) == .success else { return false }
            return (names as? [String])?.contains(kAXPressAction) == true
        }, same: { CFEqual($0, $1) }, hit: { point in
            try self.checkTime()
            var node: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &node) == .success,
                  let node, let top = try? self.checked(node) else { return nil }
            // Sheets, popovers and menus have their own top level element.
            guard MacElement(ref: top) != window else { return top }
            return MacElement(ref: try self.element(top, kAXTopLevelUIElementAttribute)) == window ? top : nil
        }, expired: expired)
    }
}
