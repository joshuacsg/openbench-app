import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Keep one instance per client. A listing belongs to one running application.
/// All failures are deliberately free of application, window and menu data.
@MainActor
final class MacCommands {
    enum Failure: Error {
        case unavailable, staleCommand, invalidDisplay, cannotMove, actionFailed
        // Reasons a viewer may be told. They carry no app or window data.
        case permission, secure
    }

    private var listing: MacCommandListing<NSRunningApplication>?

    init() {}

    func context() -> (bundleID: String, name: String, textFocused: Bool) {
        let ax = MacAX(milliseconds: 40)
        guard let target = try? target(ax), let name = target.app.localizedName,
              isCurrent(target.app) else {
            listing = nil
            return ("", "", false)
        }
        if listing?.app != target.app { listing = nil }
        return (target.bundleID, name, target.textFocused)
    }

    func commands() -> [[String]] {
        listing = nil
        let ax = MacAX(milliseconds: 120)
        do {
            let target = try target(ax)
            let paths = try ax.menu(in: target.element).map(\.path)
            guard isCurrent(target.app) else { return [] }
            listing = MacCommandListing(app: target.app, bundleID: target.bundleID, paths: Set(paths))
            return paths
        } catch {
            return []
        }
    }

    func run(path: [String], bundleID: String) throws {
        guard let listing, let front = NSWorkspace.shared.frontmostApplication,
              listing.accepts(path, bundleID: bundleID, front: front), isCurrent(front) else {
            throw Failure.staleCommand
        }
        let ax = MacAX(milliseconds: 100)
        let target = try target(ax)
        guard target.app == listing.app,
              let command = try ax.menu(in: target.element, matching: path).first else {
            throw Failure.staleCommand
        }
        // Never press an object retained from discovery. Check focus and the
        // live leaf again after walking the hierarchy, just before dispatch.
        try revalidate(target, ax)
        let leaf = try ax.item(command.node, topLevel: false)
        guard leaf.title == path.last, leaf.enabled,
              try ax.children(command.node, limit: 1).isEmpty,
              try ax.flag(target.element, kAXFrontmostAttribute),
              isCurrent(target.app) else { throw Failure.staleCommand }
        try ax.checkTime()
        guard AXUIElementPerformAction(command.node, kAXPressAction as CFString) == .success else {
            // A timeout can mean the action was already performed. Never retry.
            throw Failure.actionFailed
        }
    }

    func moveWindow(to displayID: UInt32) throws {
        try move(to: displayID)
    }

    func moveWindowToNextDisplay() throws {
        try move(to: nil)
    }

    private func move(to requested: UInt32?) throws {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw Failure.invalidDisplay }
        let displays = screens.compactMap { screen -> MacDisplay? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return MacDisplay(id: number.uint32Value, frame: screen.frame,
                              visible: screen.visibleFrame, primaryTop: primary.frame.maxY)
        }
        let ax = MacAX(milliseconds: 80)
        let target = try target(ax)
        let window = target.window
        var settable = DarwinBoolean(false)
        let position = kAXPositionAttribute as CFString
        guard try ax.flag(window, kAXMinimizedAttribute) == false,
              AXUIElementIsAttributeSettable(window, position, &settable) == .success,
              settable.boolValue else { throw Failure.cannotMove }
        let frame = try ax.frame(window)
        guard var point = MacDisplay.destination(for: frame, displays: displays, requested: requested),
              let value = AXValueCreate(.cgPoint, &point) else { throw Failure.invalidDisplay }
        try revalidate(target, ax)
        guard try ax.flag(target.element, kAXFrontmostAttribute), isCurrent(target.app) else {
            throw Failure.unavailable
        }
        try ax.checkTime()
        guard AXUIElementSetAttributeValue(window, position, value) == .success else {
            throw Failure.cannotMove
        }
    }

    struct Target {
        let app: NSRunningApplication
        let bundleID: String
        let element: AXUIElement
        let window: AXUIElement
        let focus: AXUIElement
        let textFocused: Bool
    }

    private func isCurrent(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.isActive && !IsSecureEventInputEnabled()
            && NSWorkspace.shared.frontmostApplication == app
    }

    /// The app, window and focused element right now, or the reason there is none.
    func target(_ ax: MacAX) throws -> Target {
        guard AXIsProcessTrusted() else { throw Failure.permission }
        guard !IsSecureEventInputEnabled() else { throw Failure.secure }
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy == .regular, app != NSRunningApplication.current,
              let url = app.bundleURL, !url.path.hasPrefix("/System/Library/"),
              let id = app.bundleIdentifier, MacMenuPolicy.permitsApp(id), isCurrent(app) else {
            throw Failure.unavailable
        }
        let element = try ax.application(pid: app.processIdentifier)
        guard try !ax.protectedContent(element) else { throw Failure.secure }
        guard try ax.flag(element, kAXFrontmostAttribute) else { throw Failure.unavailable }
        let window = try ax.element(element, kAXFocusedWindowAttribute)
        guard try !ax.protectedContent(window) else { throw Failure.secure }
        guard try ax.string(window, kAXRoleAttribute) == kAXWindowRole,
              try ax.string(window, kAXSubroleAttribute) == kAXStandardWindowSubrole,
              try !ax.flag(window, kAXModalAttribute) else { throw Failure.unavailable }
        let focus = try ax.element(element, kAXFocusedUIElementAttribute)
        guard try !ax.protectedContent(focus) else { throw Failure.secure }
        let role = try ax.string(focus, kAXRoleAttribute)
        let subrole = try ax.optionalSubrole(focus)
        guard !MacMenuPolicy.isSecure(role: role, subrole: subrole) else { throw Failure.secure }
        // AXWindow would also match controls in a sheet attached to this window.
        if !CFEqual(focus, window) {
            let top = try ax.element(focus, kAXTopLevelUIElementAttribute)
            guard CFEqual(top, window) else { throw Failure.unavailable }
        }
        guard let text = MacMenuPolicy.textFocus(role: role, subrole: subrole) else {
            throw Failure.unavailable
        }
        return Target(app: app, bundleID: id, element: element, window: window, focus: focus, textFocused: text)
    }

    private func revalidate(_ original: Target, _ ax: MacAX) throws {
        let current = try target(ax)
        guard current.app == original.app, CFEqual(current.window, original.window) else {
            throw Failure.unavailable
        }
    }
}

extension MacCommands {
    /// The display that holds the focused window. Unlike `target`, this admits
    /// sheets, dialogs and modal windows, because it reads only a frame: no
    /// title, role, menu or child. nil in an app the policy keeps private.
    func focusedDisplay() -> UInt32? {
        let screens = NSScreen.screens
        guard screens.count > 1, let primary = screens.first, AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication, app != NSRunningApplication.current,
              let url = app.bundleURL, !url.path.hasPrefix("/System/Library/"),
              let id = app.bundleIdentifier, MacMenuPolicy.permitsApp(id), isCurrent(app) else { return nil }
        let displays = screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
                MacDisplay(id: $0.uint32Value, frame: screen.frame, visible: screen.visibleFrame,
                           primaryTop: primary.frame.maxY)
            }
        }
        let ax = MacAX(milliseconds: 40)
        guard let element = try? ax.application(pid: app.processIdentifier),
              let window = try? ax.element(element, kAXFocusedWindowAttribute),
              let frame = try? ax.frame(window), isCurrent(app) else { return nil }
        return MacDisplay.holding(frame, displays: displays)
    }
}

struct MacCommandListing<App: Equatable> {
    let app: App
    let bundleID: String
    let paths: Set<[String]>

    func accepts(_ path: [String], bundleID: String, front: App) -> Bool {
        front == app && self.bundleID == bundleID && MacMenuPolicy.allows(path) && paths.contains(path)
    }
}

extension MacCommands {
    /// The app and window that pass every check above, for other features.
    func eligible() -> (app: NSRunningApplication, bundleID: String, window: AXUIElement)? {
        guard let target = try? target(MacAX(milliseconds: 60)) else { return nil }
        return (target.app, target.bundleID, target.window)
    }
}

enum MacMenuPolicy {
    static func permitsApp(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        guard !id.isEmpty else { return false }
        return !["com.apple.loginwindow", "com.apple.security", "com.apple.systempreferences",
                 "com.apple.systemsettings", "com.apple.systemuiserver", "com.apple.controlcenter",
                 "com.apple.dock", "com.apple.notificationcenterui", "com.apple.auth",
                 "com.apple.coreauth", "com.apple.keychainaccess", "com.apple.passwords",
                 "com.apple.screensaver", "com.apple.finder", "com.apple.tcc",
                 "com.agilebits.", "com.1password.", "com.bitwarden."].contains { id.hasPrefix($0) }
    }

    static func isSecure(role: String, subrole: String?) -> Bool {
        role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole
    }

    // nil means the entire target is ineligible, including window operations.
    static func textFocus(role: String, subrole: String?) -> Bool? {
        guard !role.isEmpty, !isSecure(role: role, subrole: subrole), role != kAXSheetRole,
              subrole != kAXDialogSubrole, subrole != kAXSystemDialogSubrole else { return nil }
        return [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
    }

    // Only descend through these prefixes. Never export arbitrary labels or
    // accept a caller-supplied action, selector, key equivalent or AX attribute.
    static let paths = [
        ["Edit", "Select All"], ["Edit", "Find", "Find…"], ["Edit", "Find", "Find..."],
        ["Edit", "Find", "Find Next"], ["Edit", "Find", "Find Previous"],
        ["Edit", "Find", "Jump to Selection"], ["Edit", "Find…"],
        ["View", "Zoom In"], ["View", "Zoom Out"], ["View", "Actual Size"],
        ["View", "Zoom to Fit"], ["View", "Reset Zoom"], ["View", "Enter Full Screen"],
        ["View", "Exit Full Screen"], ["View", "Show Sidebar"], ["View", "Hide Sidebar"],
        ["View", "Show Toolbar"], ["View", "Hide Toolbar"], ["View", "Show Tab Bar"],
        ["View", "Hide Tab Bar"], ["View", "Show Status Bar"], ["View", "Hide Status Bar"],
        ["View", "Show All Tabs"], ["View", "Show Ruler"], ["View", "Hide Ruler"],
        ["View", "Zoom", "Zoom In"], ["View", "Zoom", "Zoom Out"],
        ["View", "Zoom", "Actual Size"], ["Tab", "Select Next Tab"],
        ["Tab", "Select Previous Tab"], ["Tab", "Show Next Tab"], ["Tab", "Show Previous Tab"]
    ]

    static func allows(_ path: [String]) -> Bool {
        (2...3).contains(path.count) && path.allSatisfy { $0.utf8.count <= 64 } && paths.contains(path)
    }
}

/// Generic so synthetic trees exercise the same resolution as live AX menus.
struct MacMenu<Node> {
    typealias Item = (title: String?, enabled: Bool)
    let children: (Node, Int) throws -> [Node]
    let item: (Node, Bool) throws -> Item
    let isMenu: (Node) throws -> Bool

    func resolve(_ bar: Node, matching path: [String]? = nil) throws -> [(path: [String], node: Node)] {
        if let path, !MacMenuPolicy.allows(path) { return [] }
        var remaining = 192
        var result: [(path: [String], node: Node)] = []

        func visit(_ menu: Node, prefix: [String], candidates: [[String]]) throws {
            let nodes = try children(menu, min(remaining, 64))
            remaining -= nodes.count
            // Inspect the full sibling set before admitting any match. Even a
            // disabled duplicate makes a title ambiguous.
            var matches: [(Node, String, Bool)] = []
            var seen = Set<String>()
            var duplicates = Set<String>()
            for node in nodes {
                let info = try item(node, prefix.isEmpty)
                guard let title = info.title, title.utf8.count <= 64,
                      candidates.contains(where: { $0[prefix.count] == title }) else { continue }
                if !seen.insert(title).inserted { duplicates.insert(title) }
                matches.append((node, title, info.enabled))
            }
            for (node, title, enabled) in matches where enabled && !duplicates.contains(title) {
                let next = prefix + [title]
                let options = candidates.filter { $0.starts(with: next) }
                let submenu = try children(node, 1)
                if submenu.isEmpty {
                    if options.contains(next) { result.append((next, node)) }
                } else if let child = submenu.first, try isMenu(child) {
                    let deeper = options.filter { $0.count > next.count }
                    if !deeper.isEmpty { try visit(child, prefix: next, candidates: deeper) }
                }
            }
        }
        try visit(bar, prefix: [], candidates: path.map { [$0] } ?? MacMenuPolicy.paths)
        return result
    }
}

/// One synchronous request. AX timeouts apply to individual object references,
/// so configure every returned element, never the process-wide AX timeout.
final class MacAX {
    private let deadline: ContinuousClock.Instant
    private var owner: pid_t = 0
    private let unavailable = MacCommands.Failure.unavailable

    /// An app's first answer can take far longer than the next ones. Allow for
    /// that only where nothing else waits for it.
    private let messageTimeout: Float

    init(milliseconds: Int, messageTimeout: Float = 0.025) {
        deadline = .now + .milliseconds(milliseconds)
        self.messageTimeout = messageTimeout
    }

    func checkTime() throws {
        guard ContinuousClock.now < deadline else { throw unavailable }
    }

    func application(pid: pid_t) throws -> AXUIElement {
        guard pid > 0, owner == 0 || owner == pid else { throw unavailable }
        owner = pid
        return try checked(AXUIElementCreateApplication(pid))
    }

    func checked(_ object: CFTypeRef) throws -> AXUIElement {
        try checkTime()
        guard CFGetTypeID(object) == AXUIElementGetTypeID() else { throw unavailable }
        let node = object as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementSetMessagingTimeout(node, messageTimeout) == .success,
              AXUIElementGetPid(node, &pid) == .success, pid == owner else { throw unavailable }
        return node
    }

    private func attribute(_ node: AXUIElement, _ key: String) throws -> CFTypeRef {
        try checkTime()
        var object: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &object) == .success,
              let object else { throw unavailable }
        return object
    }

    func element(_ node: AXUIElement, _ key: String) throws -> AXUIElement {
        try checked(attribute(node, key))
    }

    func flag(_ node: AXUIElement, _ key: String) throws -> Bool {
        let value = try attribute(node, key)
        guard CFGetTypeID(value) == CFBooleanGetTypeID(), let flag = value as? Bool else { throw unavailable }
        return flag
    }

    func string(_ node: AXUIElement, _ key: String) throws -> String {
        guard let string = try attribute(node, key) as? String else { throw unavailable }
        return string
    }

    func protectedContent(_ node: AXUIElement) throws -> Bool {
        let key = NSAccessibility.Attribute.containsProtectedContent.rawValue
        guard let value = try optionalAttribute(node, key) else { return false }
        guard CFGetTypeID(value) == CFBooleanGetTypeID(), let flag = value as? Bool else { throw unavailable }
        return flag
    }

    func optionalSubrole(_ node: AXUIElement) throws -> String? {
        guard let value = try optionalAttribute(node, kAXSubroleAttribute) else { return nil }
        guard let subrole = value as? String else { throw unavailable }
        return subrole
    }

    func optionalString(_ node: AXUIElement, _ key: String) throws -> String? {
        try optionalAttribute(node, key) as? String
    }

    private func optionalAttribute(_ node: AXUIElement, _ key: String) throws -> CFTypeRef? {
        try checkTime()
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(node, key as CFString, &value) {
        case .attributeUnsupported, .noValue: return nil
        case .success:
            guard let value else { throw unavailable }
            return value
        default: throw unavailable
        }
    }

    func frame(_ window: AXUIElement) throws -> CGRect {
        let point = try attribute(window, kAXPositionAttribute)
        let size = try attribute(window, kAXSizeAttribute)
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard CFGetTypeID(point) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(point as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { throw unavailable }
        return CGRect(origin: origin, size: dimensions)
    }

    func children(_ node: AXUIElement, limit: Int) throws -> [AXUIElement] {
        try checkTime()
        let key = kAXChildrenAttribute as CFString
        var count = 0
        let status = AXUIElementGetAttributeValueCount(node, key, &count)
        if status == .attributeUnsupported || status == .noValue { return [] }
        guard status == .success, count >= 0, count <= limit else { throw unavailable }
        if count == 0 { return [] }
        try checkTime()
        var array: CFArray?
        // Request one extra to detect growth between the count and fetch.
        guard AXUIElementCopyAttributeValues(node, key, 0, count + 1, &array) == .success,
              let objects = array as? [AnyObject], objects.count == count else { throw unavailable }
        return try objects.map(checked)
    }

    func item(_ node: AXUIElement, topLevel: Bool) throws -> MacMenu<AXUIElement>.Item {
        let expected = topLevel ? kAXMenuBarItemRole : kAXMenuItemRole
        guard try string(node, kAXRoleAttribute) == expected,
              let label = try optionalAttribute(node, kAXTitleAttribute) as? String,
              !label.isEmpty, label.utf8.count <= 64 else { return (nil, false) }
        // Ignore separators and unrelated entries without probing them further.
        guard MacMenuPolicy.paths.contains(where: { topLevel ? $0.first == label : $0.dropFirst().contains(label) })
        else { return (nil, false) }
        return (label, try flag(node, kAXEnabledAttribute))
    }

    func menu(in app: AXUIElement, matching path: [String]? = nil) throws
        -> [(path: [String], node: AXUIElement)] {
        let bar = try element(app, kAXMenuBarAttribute)
        guard try string(bar, kAXRoleAttribute) == kAXMenuBarRole else { throw unavailable }
        let tree = MacMenu<AXUIElement>(children: children, item: item,
                                        isMenu: { try self.string($0, kAXRoleAttribute) == kAXMenuRole })
        return try tree.resolve(bar, matching: path)
    }
}

struct MacDisplay {
    let id: UInt32
    let frame: CGRect
    let visible: CGRect

    // AppKit and AX both use logical points, even across mixed backing scales.
    // AppKit y grows up from the primary bottom, AX y down from its top.
    init(id: UInt32, frame: CGRect, visible: CGRect, primaryTop: CGFloat) {
        func convert(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
        }
        self.id = id
        self.frame = convert(frame)
        self.visible = convert(visible)
    }

    static func destination(for window: CGRect, displays: [Self], requested: UInt32?) -> CGPoint? {
        func overlap(_ display: Self) -> CGFloat {
            let rect = display.frame.intersection(window)
            return rect.isNull ? 0 : rect.width * rect.height
        }
        guard window.size.width > 0, window.size.height > 0,
              window.minX.isFinite, window.minY.isFinite, window.maxX.isFinite, window.maxY.isFinite,
              let index = displays.indices.max(by: { overlap(displays[$0]) < overlap(displays[$1]) }),
              overlap(displays[index]) > 0 else { return nil }
        let source = displays[index].visible
        let target: CGRect
        if let requested {
            guard requested != 0, let display = displays.first(where: { $0.id == requested }) else { return nil }
            target = display.visible
        } else {
            guard displays.count > 1 else { return nil }
            target = displays[(index + 1) % displays.count].visible
        }
        guard !source.isEmpty, !target.isEmpty else { return nil }
        // Preserve the relative position within the available travel. Pin
        // oversized windows at the top/left without changing their size.
        func offset(_ delta: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            let fraction = from > 0 ? min(1, max(0, delta / from)) : 0.5
            return fraction * max(0, to)
        }
        let x = target.minX + offset(window.minX - source.minX, source.width - window.width, target.width - window.width)
        let y = target.minY + offset(window.minY - source.minY, source.height - window.height, target.height - window.height)
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }
}

extension MacDisplay {
    /// The display with most of a window. nil when no display has 60% of it,
    /// so a window being dragged across an edge does not count for either.
    static func holding(_ window: CGRect, displays: [Self]) -> UInt32? {
        guard window.width > 0, window.height > 0, window.minX.isFinite, window.minY.isFinite,
              window.maxX.isFinite, window.maxY.isFinite else { return nil }
        let shares = displays.map { display -> (id: UInt32, area: CGFloat) in
            let rect = display.frame.intersection(window)
            return (display.id, rect.isNull ? 0 : rect.width * rect.height)
        }
        guard let best = shares.max(by: { $0.area < $1.area }),
              best.area >= window.width * window.height * 0.6 else { return nil }
        return best.id
    }
}
