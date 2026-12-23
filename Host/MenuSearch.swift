import AppKit
import ApplicationServices

struct MenuEntry: Equatable, Sendable {
    let path: [String]
    let enabled: Bool
}

struct MenuFacts<Node> {
    /// Nil for separators and anything that isn't a menu item.
    let title: String?
    let enabled: Bool
    let submenu: Node?
}

/// Generic so synthetic trees exercise the same walk as live menus.
struct MenuIndex<Node> {
    static var maximumNodes: Int { 1_500 }
    static var maximumSiblings: Int { 64 }
    static var maximumDepth: Int { 4 }

    /// Nil when a menu is longer than `maximumSiblings`.
    let children: (Node) throws -> [Node]?
    let facts: (Node) throws -> MenuFacts<Node>
    var expired: () -> Bool = { false }

    static func usable(_ title: String?) -> String? {
        guard let title, !title.isEmpty, title.utf8.count <= 64,
              title.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return title
    }

    /// Breadth first, so a budget cuts deep submenus before main menus.
    func entries(in bar: Node) -> (entries: [MenuEntry], truncated: Bool) {
        var entries: [MenuEntry] = []
        var truncated = false
        var remaining = Self.maximumNodes
        var queue: [(menu: Node, prefix: [String], enabled: Bool)] = [(bar, [], true)]
        var next = 0
        while next < queue.count {
            let (menu, prefix, reachable) = queue[next]
            next += 1
            guard !expired() else { return (entries, true) }
            // The first menu bar item is the Apple menu.
            guard let found = try? children(menu),
                  case let siblings = found.dropFirst(prefix.isEmpty ? 1 : 0),
                  siblings.count <= remaining else { truncated = true; continue }
            remaining -= siblings.count
            var items: [(title: String, facts: MenuFacts<Node>)] = []
            var counts: [String: Int] = [:]
            for node in siblings {
                guard !expired() else { return (entries, true) }
                guard let facts = try? facts(node) else { truncated = true; continue }
                guard let title = facts.title else { continue }
                counts[title, default: 0] += 1
                items.append((title, facts))
            }
            for (title, facts) in items where counts[title] == 1 {
                let path = prefix + [title]
                if let submenu = facts.submenu {
                    if path.count < Self.maximumDepth { queue.append((submenu, path, reachable && facts.enabled)) }
                    else { truncated = true }
                } else if !prefix.isEmpty {
                    entries.append(MenuEntry(path: path, enabled: reachable && facts.enabled))
                }
            }
        }
        return (entries, truncated)
    }

    /// The one enabled item at `path`. Nil when it is gone or ambiguous.
    func resolve(_ path: [String], in bar: Node) throws -> Node? {
        guard (2...Self.maximumDepth).contains(path.count) else { return nil }
        var menu = bar
        for (depth, title) in path.enumerated() {
            guard let siblings = try children(menu) else { return nil }
            let matches = try siblings.dropFirst(depth == 0 ? 1 : 0).map { ($0, try facts($0)) }
                .filter { $0.1.title == title }
            guard matches.count == 1, let (node, facts) = matches.first, facts.enabled else { return nil }
            if depth == path.count - 1 { return facts.submenu == nil ? node : nil }
            guard let submenu = facts.submenu else { return nil }
            menu = submenu
        }
        return nil
    }

    /// Find the item again, check the app and the item itself, then press once.
    func run(_ path: [String], in bar: Node, current: () -> Bool,
             press: (Node) -> MacPress) throws -> MenuSearchMessage.Outcome {
        guard current(), let node = try resolve(path, in: bar), current() else { return .stale }
        let leaf = try facts(node)
        guard leaf.title == path.last, leaf.enabled, leaf.submenu == nil else { return .stale }
        switch press(node) {
        case .done: return .done
        case .refused: return .stale
        case .unconfirmed: return .unconfirmed
        }
    }
}

enum MenuQuery {
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Every word must appear somewhere in the path. Matches in the item's own
    /// title come first, otherwise menu order.
    static func best(_ entries: [MenuEntry], for query: String,
                     limit: Int = MenuSearchMessage.maximumResults) -> [MenuEntry] {
        let words = fold(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return [] }
        var own: [MenuEntry] = [], path: [MenuEntry] = []
        for entry in entries {
            let titles = entry.path.map(fold)
            if words.allSatisfy({ titles.last?.contains($0) == true }) { own.append(entry) }
            else if words.allSatisfy({ word in titles.contains { $0.contains(word) } }) { path.append(entry) }
        }
        return Array((own + path).prefix(limit))
    }
}

/// Searches the front app's own menus. Titles leave the Mac only as matches,
/// and are forgotten here after 30 seconds.
@MainActor
final class MenuSearch: HostFeature {
    static let name = MenuSearchMessage.feature

    /// The Mac behind a seam, so tests can change it between any two steps.
    struct Access {
        var trusted: () -> Bool
        var place: () -> MacPlace?
        var entries: @Sendable (MacPlace, MacWalk) -> (entries: [MenuEntry], truncated: Bool)?
        var run: (MacPlace, [String]) -> MenuSearchMessage.Outcome
    }

    private struct Listed {
        let place: MacPlace
        let path: [String]
        let expires: ContinuousClock.Instant
    }

    private let access: Access
    private let option: HostOption
    private let now: () -> ContinuousClock.Instant
    private var send: ((MenuSearchMessage.Reply) -> Void)?
    private var walk: MacWalk?
    private var listing: [UUID: Listed] = [:]
    private var forgetting: Task<Void, Never>?

    init(access: Access? = nil, option: HostOption? = nil,
         now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.access = access ?? .live
        self.option = option ?? .menuSearch
        self.now = now
        self.option.onChange = { [weak self] in self?.optionChanged() }
    }

    func attached(_ reply: HostFeatureReply) { attach { reply.send($0) } }

    func attach(_ send: @escaping (MenuSearchMessage.Reply) -> Void) {
        self.send = send
        optionChanged()
    }

    func detached() {
        send = nil
        forget()
    }

    /// A search still under way would send its titles after the block.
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
        listing = [:]
    }

    func receive(_ payload: Data) {
        guard let request = try? JSONDecoder().decode(MenuSearchMessage.Request.self, from: payload) else { return }
        switch request {
        case .search(let id, let query):
            Task { await search(id, query) }
        case .run(let id, let token):
            send?(.ran(id: id, outcome: run(token)))
        }
    }

    private func search(_ id: UUID, _ text: String) async {
        forget()
        guard let query = MenuSearchMessage.query(text) else { return }
        guard option.isOn, access.trusted(), let place = access.place() else {
            send?(.unavailable(id: id))
            return
        }
        let walk = MacWalk()
        self.walk = walk
        let entries = access.entries
        let found = await walk.run { () -> (matches: [MenuEntry], truncated: Bool)? in
            guard !walk.cancelled, let menus = entries(place, walk) else { return nil }
            return (MenuQuery.best(menus.entries, for: query), menus.truncated)
        }
        // A newer search, a detach or the option turned off cancels this one.
        guard !walk.cancelled, self.walk === walk else { return }
        self.walk = nil
        guard let found, access.place() == place else {
            send?(.unavailable(id: id))
            return
        }
        let expires = now().advanced(by: .seconds(30))
        let items = found.matches.map { entry in
            let token = UUID()
            if entry.enabled { listing[token] = Listed(place: place, path: entry.path, expires: expires) }
            return MenuSearchMessage.Item(token: token, path: entry.path, enabled: entry.enabled,
                                          curated: MacMenuPolicy.allows(entry.path))
        }
        forgetting = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.listing = [:]
        }
        send?(.results(id: id, bundleID: place.bundleID, items: items, truncated: found.truncated))
    }

    private func run(_ token: UUID) -> MenuSearchMessage.Outcome {
        guard option.isOn, access.trusted() else { return .unavailable }
        guard let item = listing.removeValue(forKey: token), now() < item.expires else { return .stale }
        return access.run(item.place, item.path)
    }
}

extension MenuSearch.Access {
    @MainActor static var live: Self {
        let commands = MacCommands()
        return Self(trusted: { AXIsProcessTrusted() }, place: { commands.place() }, entries: { place, walk in
            let ax = MacAX(milliseconds: 800, messageTimeout: 0.3)
            guard let bar = try? ax.menuBar(pid: place.pid) else { return nil }
            return ax.menus(expired: { walk.cancelled || ax.expired }).entries(in: bar)
        }, run: { place, path in
            let ax = MacAX(milliseconds: 200, messageTimeout: 0.05)
            do {
                return try ax.menus().run(path, in: ax.menuBar(pid: place.pid),
                                          current: { commands.place() == place },
                                          press: { place.isFront ? ax.press($0) : .refused })
            } catch { return .unavailable }
        })
    }
}

extension MacAX {
    func menuBar(pid: pid_t) throws -> AXUIElement {
        let bar = try element(application(pid: pid), kAXMenuBarAttribute)
        guard try string(bar, kAXRoleAttribute) == kAXMenuBarRole else { throw MacCommands.Failure.unavailable }
        return bar
    }

    func menus(expired: @escaping () -> Bool = { false }) -> MenuIndex<AXUIElement> {
        MenuIndex(children: { try self.bounded($0, limit: MenuIndex<AXUIElement>.maximumSiblings) }, facts: { node in
            let values = try self.values(node, [kAXRoleAttribute, kAXTitleAttribute, kAXEnabledAttribute,
                                                kAXChildrenAttribute])
            let role = values[0] as? String
            guard role == kAXMenuItemRole || role == kAXMenuBarItemRole,
                  let title = MenuIndex<AXUIElement>.usable(values[1] as? String) else {
                return MenuFacts(title: nil, enabled: false, submenu: nil)
            }
            var submenu: AXUIElement?
            if let child = (values[3] as? [AnyObject])?.first {
                let menu = try self.checked(child)
                // An unknown child is neither a menu to walk nor a plain item.
                guard try self.string(menu, kAXRoleAttribute) == kAXMenuRole else {
                    return MenuFacts(title: nil, enabled: false, submenu: nil)
                }
                submenu = menu
            }
            return MenuFacts(title: title, enabled: values[2] as? Bool == true, submenu: submenu)
        }, expired: expired)
    }
}
