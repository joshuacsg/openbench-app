// Synthetic menus only. Never reads or presses a menu of a running app.
import AppKit
import ApplicationServices
import os

private final class Item {
    var title: String?
    var enabled = true
    var submenu: Item?
    var items: [Item]
    var visits = 0
    var gone = false

    /// A menu or the bar.
    init(menu items: [Item]) { self.items = items }

    init(_ title: String?, _ items: [Item] = [], enabled: Bool = true) {
        self.title = title
        self.enabled = enabled
        self.items = []
        if !items.isEmpty { submenu = Item(menu: items) }
    }

    func at(_ path: [String]) -> Item? {
        var menu: Item? = self
        var found: Item?
        for title in path {
            found = menu?.items.first { $0.title == title }
            menu = found?.submenu
        }
        return found
    }

    func parent(of path: [String]) -> Item {
        path.count == 1 ? self : at(path.dropLast())!.submenu!
    }
}

/// Runs `step` before each read, so a test can change the menus at that moment.
private final class Tree: @unchecked Sendable {
    var bar: Item
    var reads = 0
    var before: ((Int) -> Void)?
    init(_ bar: Item) { self.bar = bar }

    func index(expired: @escaping () -> Bool = { false }) -> MenuIndex<Item> {
        MenuIndex(children: { menu in
            self.tick()
            menu.visits += 1
            return menu.items.count > MenuIndex<Item>.maximumSiblings ? nil : menu.items
        }, facts: { item in
            self.tick()
            item.visits += 1
            // Reading an element that no longer exists fails, as it does live.
            guard !item.gone else { throw MacCommands.Failure.unavailable }
            return MenuFacts(title: MenuIndex<Item>.usable(item.title), enabled: item.enabled, submenu: item.submenu)
        }, expired: expired)
    }

    private func tick() { reads += 1; before?(reads) }
}

private func english() -> Item {
    Item(menu: [
        Item("Apple", [Item("About This Mac"), Item("Force Quit…")]),
        Item("TextEdit", [Item("About TextEdit"), Item("Settings…"), Item(nil), Item("Quit TextEdit")]),
        Item("File", [Item("New"), Item("Open…"),
                      Item("Open Recent", [Item("Budget 2026.rtf"), Item("Clear Menu")]),
                      Item("Close"), Item("Save…"), Item("Duplicate", enabled: false), Item("Export as PDF…")]),
        Item("Edit", [Item("Undo", enabled: false), Item("Select All"),
                      Item("Find", [Item("Find…"), Item("Find Next")])]),
        Item("Format", [Item("Font", [Item("Bold"), Item("Italic"),
                                      Item("Kern", [Item("Use Default"), Item("Tighten")])]),
                        Item("Make Plain Text")]),
        Item("View", [Item("Zoom In"), Item("Zoom Out"), Item("Show Ruler"), Item("Show Ruler")])
    ])
}

private func german() -> Item {
    Item(menu: [
        Item("Apple", [Item("Über diesen Mac")]),
        Item("Ablage", [Item("Neu"), Item("Öffnen …"), Item("Schließen"), Item("Löschen")]),
        Item("Bearbeiten", [Item("Rückgängig"), Item("Alles auswählen"), Item("Suchen", [Item("Weitersuchen")])]),
        Item("Darstellung", [Item("Vergrößern"), Item("Lineal einblenden")])
    ])
}

private func japanese() -> Item {
    Item(menu: [
        Item("Apple", [Item("このMacについて")]),
        Item("ファイル", [Item("新規"), Item("開く…"), Item("閉じる"), Item("PDFとして書き出す…")]),
        Item("編集", [Item("取り消す"), Item("すべてを選択"), Item("検索", [Item("次を検索")])]),
        Item("表示", [Item("拡大"), Item("ルーラを表示")])
    ])
}

@MainActor private final class Mac {
    let tree: Tree
    var trusted = true
    var window = AXUIElementCreateApplication(41)
    var there = true
    var presses: [String] = []
    var result = MacPress.done
    var place: MacPlace? {
        there ? MacPlace(app: .current, bundleID: "org.example.Editor", window: MacElement(ref: window)) : nil
    }
    init(_ bar: Item) { tree = Tree(bar) }

    var access: MenuSearch.Access {
        let tree = tree
        return .init(trusted: { self.trusted }, place: { self.place }, entries: { _, walk in
            tree.index(expired: { walk.cancelled }).entries(in: tree.bar)
        }, run: { place, path in
            (try? tree.index().run(path, in: tree.bar, current: { self.place == place }, press: {
                self.presses.append($0.title ?? "")
                return self.result
            })) ?? .unavailable
        })
    }
}

@main
@MainActor
private enum MenuSearchTests {
    static func main() async throws {
        matching()
        limits()
        try mutations()
        try await feature()
        print("Menu search checks passed")
    }

    static func matching() {
        func top(_ bar: Item, _ query: String) -> String? {
            let menus = Tree(bar).index().entries(in: bar)
            precondition(!menus.truncated)
            return MenuQuery.best(menus.entries, for: query).first?.path.joined(separator: "/")
        }
        let cases: [(Item, [(String, String)])] = [
            (english(), [("bold", "Format/Font/Bold"), ("format bold", "Format/Font/Bold"),
                         ("BOLD font", "Format/Font/Bold"), ("tighten", "Format/Font/Kern/Tighten"),
                         ("plain", "Format/Make Plain Text"), ("budget", "File/Open Recent/Budget 2026.rtf"),
                         ("find next", "Edit/Find/Find Next"), ("quit", "TextEdit/Quit TextEdit"),
                         ("pdf", "File/Export as PDF…"), ("  zoom   out ", "View/Zoom Out"),
                         ("close", "File/Close"), ("file new", "File/New")]),
            (german(), [("loschen", "Ablage/Löschen"), ("LÖSCHEN", "Ablage/Löschen"),
                        ("offnen", "Ablage/Öffnen …"), ("ablage neu", "Ablage/Neu"),
                        ("weiter", "Bearbeiten/Suchen/Weitersuchen"), ("ruckgangig", "Bearbeiten/Rückgängig"),
                        ("alles", "Bearbeiten/Alles auswählen"), ("vergro", "Darstellung/Vergrößern"),
                        ("lineal", "Darstellung/Lineal einblenden"), ("suchen", "Bearbeiten/Suchen/Weitersuchen")]),
            (japanese(), [("新規", "ファイル/新規"), ("開く", "ファイル/開く…"), ("ｐｄｆ", "ファイル/PDFとして書き出す…"),
                          ("すべて", "編集/すべてを選択"), ("次を検索", "編集/検索/次を検索"),
                          ("ルーラ", "表示/ルーラを表示"), ("表示 拡大", "表示/拡大"), ("閉じる", "ファイル/閉じる")])
        ]
        var passed = 0
        for (bar, queries) in cases {
            for (query, expected) in queries {
                let found = top(bar, query)
                precondition(found == expected, "\(query): \(found ?? "nothing")")
                passed += 1
            }
            // The Apple menu is never opened, not even its title.
            precondition(bar.items[0].visits == 0 && bar.items[0].submenu!.items.allSatisfy { $0.visits == 0 })
        }
        precondition(passed == 30)
        precondition(top(english(), "about this mac") == nil && top(english(), "force quit") == nil)
        // Two items with one title can't be told apart later.
        precondition(top(english(), "ruler") == nil)

        let bar = english()
        let entries = Tree(bar).index().entries(in: bar).entries
        precondition(entries.first { $0.path.last == "Duplicate" }?.enabled == false)
        // An item's own title ranks above a match in its parents.
        let ranked = MenuQuery.best([.init(path: ["Find", "Next"], enabled: true),
                                     .init(path: ["Edit", "Find"], enabled: true)], for: "find")
        precondition(ranked.map { $0.path.last } == ["Find", "Next"])
        precondition(MenuSearchMessage.query(" a ") == nil && MenuSearchMessage.query("新規") == "新規")
        precondition(MenuSearchMessage.query(String(repeating: "a", count: 65)) == nil)
        print("  30 of 30 matches")
    }

    static func limits() {
        // 10,000 nodes in menus of 50.
        func branch(_ name: String, _ depth: Int) -> Item {
            Item(name, (0..<50).map { depth == 0 ? Item("\(name) \($0)") : branch("\(name) \($0)", depth - 1) })
        }
        let large = Item(menu: [Item("Apple")] + (0..<4).map { branch("Menu \($0)", 1) })
        let tree = Tree(large)
        let result = tree.index().entries(in: large)
        var visited = 0
        func count(_ item: Item) { visited += item.title == nil ? 0 : item.visits; item.items.forEach(count); item.submenu.map(count) }
        count(large)
        precondition(result.truncated && visited <= 1_500 && visited > 1_400, "\(visited)")
        precondition(MenuQuery.best(result.entries, for: "menu").count == 40)

        let wide = Item(menu: [Item("Apple"), Item("Bookmarks", (0..<65).map { Item("Page \($0)") }),
                               Item("File", [Item("Close")])])
        let some = Tree(wide).index().entries(in: wide)
        precondition(some.truncated && some.entries.map(\.path) == [["File", "Close"]])

        let deep = Item(menu: [Item("Apple"), Item("A", [Item("B", [Item("C", [Item("D", [Item("E")])])])])])
        let cut = Tree(deep).index().entries(in: deep)
        precondition(cut.truncated && cut.entries.isEmpty)
        // A parent that is off turns off everything below it.
        let off = Item(menu: [Item("Apple"), Item("A", [Item("B", [Item("C")], enabled: false)])])
        precondition(Tree(off).index().entries(in: off).entries == [.init(path: ["A", "B", "C"], enabled: false)])

        var checks = 0
        let late = Tree(english()).index(expired: { checks += 1; return checks > 20 }).entries(in: english())
        precondition(late.truncated)
        let long = Item(menu: [Item("Apple"), Item("A", [Item(String(repeating: "x", count: 65)), Item("Two\nlines")])])
        precondition(Tree(long).index().entries(in: long).entries.isEmpty)
        print("  10,000 items stop after \(visited)")
    }

    /// Change the Mac before every single read between the search and the press.
    static func mutations() throws {
        typealias Change = (name: String, apply: (Mac, [String]) -> Void)
        let changes: [Change] = [
            ("rename", { $0.tree.bar.at($1)?.title = "Something else" }),
            ("disable", { $0.tree.bar.at($1)?.enabled = false }),
            ("remove", { mac, path in
                mac.tree.bar.at(path)?.gone = true
                mac.tree.bar.parent(of: path).items.removeAll { $0.title == path.last }
            }),
            ("move", { mac, path in
                guard let item = mac.tree.bar.at(path) else { return }
                mac.tree.bar.parent(of: path).items.removeAll { $0 === item }
                mac.tree.bar.items[1].submenu!.items.append(item)
            }),
            ("submenu", { $0.tree.bar.at($1)?.submenu = Item(menu: [Item("New child")]) }),
            ("window", { mac, _ in mac.window = AXUIElementCreateApplication(42) }),
            ("app", { mac, _ in mac.there = false })
        ]
        let paths = [["File", "Close"], ["Format", "Font", "Bold"], ["Format", "Font", "Kern", "Tighten"],
                     ["Edit", "Find", "Find Next"], ["File", "Open Recent", "Budget 2026.rtf"]]
        var cases = 0
        for path in paths {
            let still = Mac(english())
            let place = still.place!
            precondition(still.access.run(place, path) == .done && still.presses == [path.last!])
            let reads = still.tree.reads
            for change in changes {
                // Before the press begins.
                let mac = Mac(english())
                change.apply(mac, path)
                precondition(mac.access.run(place, path) != .done && mac.presses.isEmpty, change.name)
                cases += 1
                // Before each read while it is under way, the last one included.
                for moment in stride(from: 1, through: reads, by: 3) + [reads] {
                    let mac = Mac(english())
                    var changed = false, listed = false
                    let menu = mac.tree.bar.parent(of: path)
                    mac.tree.before = {
                        guard $0 == moment else { return }
                        listed = menu.visits > 0
                        changed = true
                        change.apply(mac, path)
                    }
                    let outcome = mac.access.run(place, path)
                    precondition(changed)
                    // `current` is checked for the last time just before the final read.
                    if moment == reads, change.name == "window" || change.name == "app" { continue }
                    // Moved within the last milliseconds, after its menu was listed. It
                    // is still the same live item with the same title, so it runs.
                    if change.name == "move", listed { continue }
                    precondition(outcome != .done && mac.presses.isEmpty, "\(change.name) before read \(moment)")
                    cases += 1
                }
            }
            // A second item with the same title makes the path ambiguous.
            let twins = Mac(english())
            twins.tree.bar.parent(of: path).items.append(Item(path.last!))
            precondition(twins.access.run(place, path) == .stale && twins.presses.isEmpty)
            cases += 1
        }
        precondition(cases >= 200, "\(cases)")
        print("  0 presses across \(cases) changes")
    }

    static func feature() async throws {
        let suite = "fastport.menu-search.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let option = HostOption("menus", defaults: defaults)
        precondition(!option.isOn)
        var time = ContinuousClock.now
        let mac = Mac(english())
        let search = MenuSearch(access: mac.access, option: option, now: { time })
        var sent: [MenuSearchMessage.Reply] = []
        search.attach { sent.append($0) }
        precondition(sent == [.offered(false)])

        func ask(_ request: MenuSearchMessage.Request) async throws -> MenuSearchMessage.Reply? {
            sent = []
            search.receive(try JSONEncoder().encode(request))
            for _ in 0..<200 where sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            return sent.first
        }

        // The Mac refuses by itself. Hiding the search in the viewer isn't enough.
        let id = UUID()
        var answer = try await ask(.search(id: id, query: "close"))
        precondition(answer == .unavailable(id: id) && mac.tree.reads == 0)
        answer = try await ask(.run(id: id, token: UUID()))
        precondition(answer == .ran(id: id, outcome: .unavailable) && mac.tree.reads == 0)

        sent = []
        option.isOn = true
        precondition(sent == [.offered(true)] && HostOption("menus", defaults: defaults).isOn)
        mac.trusted = false
        answer = try await ask(.search(id: id, query: "close"))
        precondition(answer == .unavailable(id: id) && mac.tree.reads == 0)
        mac.trusted = true

        func items(_ query: String) async throws -> [MenuSearchMessage.Item] {
            guard case .results(_, let bundle, let items, let truncated) = try await ask(.search(id: UUID(), query: query))
            else { preconditionFailure("no results") }
            precondition(bundle == "org.example.Editor" && !truncated)
            return items
        }
        var found = try await items("zoom")
        precondition(found.map(\.path) == [["View", "Zoom In"], ["View", "Zoom Out"]] && found.allSatisfy(\.curated))
        found = try await items("close")
        precondition(found.map(\.path) == [["File", "Close"]] && !found[0].curated)

        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .done) && mac.presses == ["Close"])
        // One use only.
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .stale) && mac.presses.count == 1)

        found = try await items("close")
        time = time.advanced(by: .seconds(31))
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .stale) && mac.presses.count == 1)

        // Disabled items are shown but their token does nothing.
        found = try await items("duplicate")
        precondition(!found[0].enabled)
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .stale) && mac.presses.count == 1)

        found = try await items("close")
        mac.result = .unconfirmed
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .unconfirmed) && mac.presses.count == 2)

        // Turning the option off or detaching forgets the list.
        found = try await items("close")
        option.isOn = false
        option.isOn = true
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .stale))
        found = try await items("close")
        search.detached()
        search.attach { sent.append($0) }
        answer = try await ask(.run(id: id, token: found[0].token))
        precondition(answer == .ran(id: id, outcome: .stale) && mac.presses.count == 2)

        // View only ends a search that is still walking the menus.
        let entered = OSAllocatedUnfairLock(initialState: false)
        let resume = DispatchSemaphore(value: 0)
        let held = HostOption("menus.held", defaults: defaults)
        held.isOn = true
        var slow = mac.access
        let walkMenus = slow.entries
        slow.entries = { place, walk in
            entered.withLock { $0 = true }
            precondition(resume.wait(timeout: .now() + 5) == .success, "menu walk was never released")
            return walkMenus(place, walk)
        }
        let blocked = MenuSearch(access: slow, option: held)
        var titles: [MenuSearchMessage.Reply] = []
        blocked.attach { titles.append($0) }
        blocked.receive(try JSONEncoder().encode(MenuSearchMessage.Request.search(id: UUID(), query: "close")))
        for _ in 0..<400 {
            if entered.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(entered.withLock { $0 }, "the test never entered the menu walk")
        blocked.controlBlocked()
        resume.signal()
        // A later walk on the same serial queue proves the held one finished.
        await MacWalk().run {}
        await Task.yield()
        precondition(titles == [.offered(true)], "titles left after the block")

        // The next pairing doesn't inherit this one's permission.
        sent = []
        search.pairingEnded()
        precondition(sent == [.offered(false)] && !option.isOn && !HostOption("menus", defaults: defaults).isOn)
        option.isOn = true

        // Only the latest of several searches answers.
        sent = []
        let last = UUID()
        for query in ["cl", "clo"] {
            search.receive(try JSONEncoder().encode(MenuSearchMessage.Request.search(id: UUID(), query: query)))
        }
        search.receive(try JSONEncoder().encode(MenuSearchMessage.Request.search(id: last, query: "close")))
        try await Task.sleep(for: .milliseconds(300))
        precondition(sent.count == 1)
        guard case .results(last, _, _, _) = sent[0] else { preconditionFailure("wrong search") }
        search.receive(Data("{}".utf8))

        // The largest answer still fits one packet.
        let full = MenuSearchMessage.Reply.results(id: UUID(), bundleID: String(repeating: "b", count: 100), items:
            (0..<40).map { _ in .init(token: UUID(), path: Array(repeating: String(repeating: "\"", count: 64), count: 4),
                                      enabled: true, curated: false) }, truncated: true)
        let bytes = try JSONEncoder().encode(full)
        precondition(CompanionMessage.validFeature(MenuSearch.name, bytes))
        precondition(CompanionMessage.feature(name: MenuSearch.name, payload: bytes).frame() != nil)
    }
}
