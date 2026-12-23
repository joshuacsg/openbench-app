// Synthetic windows only. Never reads or presses a control of a running app.
import AppKit
import ApplicationServices

private final class Element {
    var facts: ControlFacts
    var children: [Element]
    weak var parent: Element?
    var pressable: Bool
    var gone = false
    var visits = 0
    /// Something a person typed. It must never leave the Mac.
    var value = "SENTINEL-4711"

    init(_ role: String, _ name: String? = nil, _ frame: CGRect, subrole: String? = nil, pressable: Bool? = nil,
         _ children: [Element] = []) {
        facts = ControlFacts(role: role, subrole: subrole, name: name, enabled: true, protected: false, frame: frame)
        self.children = children
        self.pressable = pressable ?? (role == kAXButtonRole)
        for child in children { child.parent = self }
    }

    func change(name: String? = nil, frame: CGRect? = nil, enabled: Bool? = nil, protected: Bool? = nil) {
        facts = ControlFacts(role: facts.role, subrole: facts.subrole, name: name ?? facts.name,
                             enabled: enabled ?? facts.enabled, protected: protected ?? facts.protected,
                             frame: frame ?? facts.frame)
    }
}

@MainActor private final class Mac {
    let window: Element
    var windowID = AXUIElementCreateApplication(41)
    var there = true
    var trusted = true
    /// Another window over part of this one.
    var cover: CGRect?
    var pointer: CGPoint? = CGPoint(x: 100, y: 100)
    var presses: [Element] = []
    var result = MacPress.done
    var reads = 0
    var before: ((Int) -> Void)?
    var displays: [UInt32: CGRect] = [1: CGRect(x: 0, y: 0, width: 1_600, height: 1_000)]
    private var elements: [Element] = []

    init(_ window: Element) { self.window = window }

    var place: MacPlace? {
        there ? MacPlace(app: .current, bundleID: "org.example.Editor", window: .init(ref: windowID)) : nil
    }

    private func tick() { reads += 1; before?(reads) }

    func finder(expired: @escaping () -> Bool = { false }) -> ControlFinder<Element> {
        ControlFinder(facts: { node in
            self.tick()
            node.visits += 1
            guard !node.gone else { throw MacCommands.Failure.unavailable }
            return node.facts
        }, parent: { $0.parent }, children: { node, limit in
            (Array(node.children.prefix(limit)), node.children.count > limit)
        }, pressable: { $0.pressable }, same: { $0 === $1 }, hit: { point in
            self.tick()
            if self.cover?.contains(point) == true { return nil }
            func deepest(_ node: Element) -> Element? {
                guard !node.gone, node.facts.frame?.contains(point) == true else { return nil }
                for child in node.children.reversed() { if let hit = deepest(child) { return hit } }
                return node
            }
            return deepest(self.window)
        }, expired: expired)
    }

    /// Elements of the synthetic tree travel through the feature as numbers.
    var access: NearbyControls.Access {
        .init(trusted: { self.trusted }, place: { self.place }, display: { self.displays[$0] }, pointer: { self.pointer },
              find: { _, point, walk in
            // The walk runs on its own queue while this actor waits for it.
            let finder = Synthetic(self)
            return finder.find(point, { walk.cancelled })
        }, press: { place, control, _ in
            (try? self.press(self.elements[Int(control.element.pid) - 100], was: control.facts, at: place)) ?? .unavailable
        })
    }

    /// Both halves in the order the host uses them.
    func press(_ node: Element, was old: ControlFacts, at place: MacPlace?) throws -> NearbyControlsMessage.Outcome {
        guard self.place == place else { return .expired }
        guard try finder().reachable(node, was: old) else { return .changed }
        return try finder().press(node, was: old, current: { self.place == place }, perform: {
            self.presses.append($0)
            return self.result
        })
    }

    fileprivate func number(_ element: Element) -> pid_t {
        elements.append(element)
        return pid_t(99 + elements.count)
    }
}

private struct Synthetic: @unchecked Sendable {
    let mac: Mac
    init(_ mac: Mac) { self.mac = mac }

    func find(_ point: CGPoint, _ expired: @escaping @Sendable () -> Bool) -> NearbyControls.Found? {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                guard let found = try? mac.finder(expired: expired).find(near: point) else { return nil }
                return NearbyControls.Found(controls: found.controls.map {
                    .init(element: MacElement(ref: AXUIElementCreateApplication(mac.number($0.node))), name: $0.name,
                          kind: $0.kind, facts: $0.facts, frame: $0.frame)
                }, unlisted: found.unlisted, truncated: found.truncated)
            }
        }
    }
}

private extension MacElement {
    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(ref, &pid)
        return pid
    }
}

@main
@MainActor
private enum NearbyControlsTests {
    /// 40 adjacent 16 point buttons in a toolbar, four rows of ten.
    static func toolbar() -> (window: Element, buttons: [Element]) {
        let buttons = (0..<40).map { index in
            Element(kAXButtonRole, "Tool \(index)", CGRect(x: 200 + index % 10 * 16, y: 200 + index / 10 * 16, width: 16, height: 16),
                    [Element(kAXImageRole, "icon", CGRect(x: 202 + index % 10 * 16, y: 202 + index / 10 * 16, width: 12, height: 12))])
        }
        let bar = Element(kAXToolbarRole, nil, CGRect(x: 200, y: 200, width: 160, height: 64), buttons)
        return (Element(kAXWindowRole, "Window", CGRect(x: 100, y: 100, width: 800, height: 600), [bar]), buttons)
    }

    static func main() async throws {
        try lookup()
        try refusals()
        try limits()
        try await feature()
        layout()
        print("Nearby control checks passed")
    }

    static func lookup() throws {
        let (window, buttons) = toolbar()
        let mac = Mac(window)
        for (index, button) in buttons.enumerated() {
            let frame = button.facts.frame!
            let point = CGPoint(x: frame.midX, y: frame.midY)
            let found = try mac.finder().find(near: point)!
            precondition(found.controls.count == 9 && found.truncated && found.unlisted == 0)
            precondition(found.controls[0].node === button, "\(index)")
            let distances = found.controls.map { ControlFinder<Element>.distance(point, $0.frame) }
            precondition(distances == distances.sorted())
            let outcome = try mac.press(button, was: found.controls[0].facts, at: mac.place)
            precondition(outcome == .done && mac.presses.last === button)
        }
        precondition(mac.presses.count == 40)
        print("  40 of 40 buttons listed first and pressed once")

        // Roles, names and state decide what is listed.
        let area = CGRect(x: 100, y: 100, width: 800, height: 600)
        func at(_ index: Int) -> CGRect { CGRect(x: 200 + index * 6, y: 200, width: 5, height: 8) }
        let disabled = Element(kAXButtonRole, "Disabled", at(4)); disabled.change(enabled: false)
        let secret = Element(kAXButtonRole, "Reveal", at(5)); secret.change(protected: true)
        let mixed = Element(kAXWindowRole, "Window", area, [
            Element(kAXButtonRole, "Reload", at(0)), Element(kAXButtonRole, nil, at(1)),
            Element(kAXButtonRole, String(repeating: "x", count: 61), at(2)),
            Element(kAXTextFieldRole, "Search", at(3), pressable: true), disabled, secret,
            Element(kAXButtonRole, "Password", at(6), subrole: kAXSecureTextFieldSubrole),
            Element(kAXButtonRole, "Not pressable", at(7), pressable: false),
            Element("AXLink", " Docs ", at(8), pressable: true),
            Element(kAXRadioButtonRole, "Tab", at(9), subrole: "AXTabButton", pressable: true),
            Element(kAXButtonRole, "Far away", CGRect(x: 600, y: 500, width: 16, height: 16))
        ])
        let found = try Mac(mixed).finder().find(near: CGPoint(x: 204, y: 204))!
        precondition(found.controls.map(\.name) == ["Reload", "Docs", "Tab"])
        precondition(found.controls.map(\.kind) == [.button, .link, .tab])
        precondition(found.unlisted == 2 && !found.truncated)
        // A button over a picture that fills the whole area.
        let picture = Element(kAXImageRole, "Photo", area)
        let over = Element(kAXWindowRole, "Window", area, [
            Element(kAXGroupRole, nil, area, [Element(kAXButtonRole, "Play", at(0)), picture])
        ])
        let above = try Mac(over).finder().find(near: CGPoint(x: 230, y: 230))!
        precondition(above.controls.map(\.name) == ["Play"])
        // Nothing there, and nothing of this window there.
        let empty = try Mac(mixed).finder().find(near: CGPoint(x: 800, y: 150))!
        precondition(empty.controls.isEmpty && !empty.truncated)
        let outside = try Mac(mixed).finder().find(near: CGPoint(x: 5, y: 5))
        precondition(outside == nil)
        // Web lists wrap each row in groups. The climb can end inside one row.
        func rows(_ groups: Int) throws -> ControlFinder<Element>.Found {
            let rows = (0..<10).map { index in
                let row = CGRect(x: 200, y: 200 + index * 20, width: 300, height: 20)
                return (0..<groups).reduce(Element("AXLink", "Row \(index)", row, pressable: true)) { inner, _ in
                    Element(kAXGroupRole, nil, row, [inner])
                }
            }
            return try Mac(Element(kAXWindowRole, "Window", area, rows)).finder().find(near: CGPoint(x: 350, y: 290))!
        }
        let deep = try rows(4)
        precondition(deep.controls.map(\.name) == ["Row 4"] && deep.truncated, "a partial list looked complete")
        // One group less and the climb ends at the window, which is everything.
        let whole = try rows(3)
        precondition(whole.controls.count == 7 && !whole.truncated)
    }

    /// Change the Mac before every read between the list and the press.
    static func refusals() throws {
        let changes: [(String, (Mac, Element) -> Void)] = [
            ("move", { $1.change(frame: $1.facts.frame!.offsetBy(dx: 16, dy: 0)) }),
            ("nudge", { $1.change(frame: $1.facts.frame!.offsetBy(dx: 0, dy: 1.5)) }),
            ("rename", { $1.change(name: "Delete") }),
            ("disable", { $1.change(enabled: false) }),
            ("protect", { $1.change(protected: true) }),
            ("remove", { $1.gone = true }),
            ("cover", { $0.cover = $1.facts.frame }),
            ("window", { mac, _ in mac.windowID = AXUIElementCreateApplication(42) }),
            ("app", { mac, _ in mac.there = false })
        ]
        var cases = 0
        for index in [0, 7, 13, 18, 24, 31, 39] {
            for (name, change) in changes {
                func attempt(_ moment: Int?) throws -> (outcome: NearbyControlsMessage.Outcome, presses: Int, reads: Int) {
                    let (window, buttons) = toolbar()
                    let mac = Mac(window), button = buttons[index]
                    let place = mac.place
                    let old = button.facts
                    if let moment { mac.before = { if $0 == moment { change(mac, button) } } }
                    else { change(mac, button) }
                    let outcome = try mac.press(button, was: old, at: place)
                    return (outcome, mac.presses.count, mac.reads)
                }
                let early = try attempt(nil)
                precondition(early.outcome != .done && early.presses == 0, name)
                cases += 1
                // Reads are: the control, the hit test, the control again.
                for moment in 1...3 {
                    let late = try attempt(moment)
                    // The hit test and the app check come before the last read.
                    if moment == 3, ["cover", "window", "app"].contains(name) { continue }
                    precondition(late.outcome != .done && late.presses == 0, "\(name) before read \(moment)")
                    cases += 1
                }
            }
        }
        precondition(cases >= 200, "\(cases)")
        print("  0 presses across \(cases) changes")
        // Rounding within a point is the same place.
        let (window, buttons) = toolbar()
        let mac = Mac(window)
        let old = buttons[3].facts
        buttons[3].change(frame: old.frame!.offsetBy(dx: 0.5, dy: 0.5))
        let outcome = try mac.finder().press(buttons[3], was: old, current: { true }, perform: { _ in .unconfirmed })
        precondition(outcome == .unconfirmed)
    }

    static func limits() throws {
        // 5,000 nodes under the point.
        let area = CGRect(x: 100, y: 100, width: 800, height: 600)
        let small = CGRect(x: 280, y: 280, width: 40, height: 40)
        let groups = (0..<50).map { _ in
            Element(kAXGroupRole, nil, small, (0..<99).map { _ in Element(kAXStaticTextRole, "text", small) })
        }
        let window = Element(kAXWindowRole, "Window", area, groups)
        let found = try Mac(window).finder().find(near: CGPoint(x: 300, y: 300))!
        var visited = window.visits
        for group in groups { visited += group.visits + group.children.reduce(0) { $0 + $1.visits } }
        // The walk, plus the few reads that found where to start.
        precondition(found.truncated && visited <= 305, "\(visited)")
        var checks = 0
        let (other, _) = toolbar()
        let late = try Mac(other).finder(expired: { checks += 1; return checks > 3 }).find(near: CGPoint(x: 210, y: 210))!
        precondition(late.truncated)
        print("  5,000 elements stop after \(visited) reads")
    }

    static func feature() async throws {
        let suite = "fastport.nearby.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let option = HostOption("controls", defaults: defaults)
        var time = ContinuousClock.now
        let (window, buttons) = toolbar()
        let mac = Mac(window)
        let feature = NearbyControls(access: mac.access, option: option, now: { time })
        var sent: [NearbyControlsMessage.Reply] = []
        feature.attach { sent.append($0) }
        precondition(sent == [.offered(false)])

        func ask(_ request: NearbyControlsMessage.Request) async throws -> NearbyControlsMessage.Reply? {
            sent = []
            feature.receive(try JSONEncoder().encode(request))
            for _ in 0..<200 where sent.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            return sent.first
        }
        func find(_ x: Double? = 208.0 / 1_600, _ y: Double? = 208.0 / 1_000, display: UInt32 = 1) async throws
            -> [NearbyControlsMessage.Item] {
            guard case .found(_, let items, _, _) = try await ask(.find(id: UUID(), displayID: display, x: x, y: y))
            else { preconditionFailure("nothing found") }
            return items
        }

        let id = UUID()
        var answer = try await ask(.find(id: id, displayID: 1, x: 0.1, y: 0.1))
        precondition(answer == .unavailable(id: id) && mac.reads == 0)
        sent = []
        option.isOn = true
        precondition(sent == [.offered(true)])
        mac.trusted = false
        answer = try await ask(.find(id: id, displayID: 1, x: 0.1, y: 0.1))
        precondition(answer == .unavailable(id: id) && mac.reads == 0)
        mac.trusted = true
        answer = try await ask(.find(id: id, displayID: 9, x: 0.1, y: 0.1))
        precondition(answer == .unavailable(id: id) && mac.reads == 0)

        var items = try await find()
        precondition(items.count == 9 && items[0].name == "Tool 0" && items[0].kind == .button)
        precondition(abs(items[0].x * 1_600 - 200) < 1e-6 && abs(items[0].h * 1_000 - 16) < 1e-6)
        for reply in sent {
            let bytes = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
            precondition(!bytes.contains("SENTINEL"))
        }
        answer = try await ask(.press(id: id, token: items[1].token))
        precondition(answer == .pressed(id: id, outcome: .done) && mac.presses.count == 1)
        // One press ends the list, for every number in it.
        for item in items.prefix(2) {
            answer = try await ask(.press(id: id, token: item.token))
            precondition(answer == .pressed(id: id, outcome: .expired))
        }
        items = try await find()
        time = time.advanced(by: .seconds(31))
        answer = try await ask(.press(id: id, token: items[0].token))
        precondition(answer == .pressed(id: id, outcome: .expired))
        items = try await find()
        buttons[0].change(name: "Delete")
        answer = try await ask(.press(id: id, token: items[0].token))
        precondition(answer == .pressed(id: id, outcome: .changed) && mac.presses.count == 1)
        items = try await find()
        option.isOn = false
        answer = try await ask(.press(id: id, token: items[0].token))
        precondition(answer == .pressed(id: id, outcome: .unavailable))
        option.isOn = true
        items = try await find()
        feature.detached()
        feature.attach { sent.append($0) }
        answer = try await ask(.press(id: id, token: items[0].token))
        precondition(answer == .pressed(id: id, outcome: .expired) && mac.presses.count == 1)

        // View only cancels a press that still waits for its last check.
        let held = HostOption("controls.held", defaults: defaults)
        held.isOn = true
        var slow = mac.access
        var walk: MacWalk?
        slow.press = { _, _, current in
            walk = current
            for _ in 0..<100 where !current.cancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return current.cancelled ? .expired : .done
        }
        let blocked = NearbyControls(access: slow, option: held)
        var replies: [NearbyControlsMessage.Reply] = []
        blocked.attach { replies.append($0) }
        blocked.receive(try JSONEncoder().encode(NearbyControlsMessage.Request
            .find(id: id, displayID: 1, x: 208.0 / 1_600, y: 208.0 / 1_000)))
        for _ in 0..<200 where replies.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        guard case .found(_, let listed, _, _)? = replies.last else { preconditionFailure("nothing found") }
        blocked.receive(try JSONEncoder().encode(NearbyControlsMessage.Request.press(id: id, token: listed[0].token)))
        for _ in 0..<200 where walk == nil { try await Task.sleep(for: .milliseconds(2)) }
        blocked.controlBlocked()
        for _ in 0..<400 where replies.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(replies.last == .pressed(id: id, outcome: .expired), "pressed after the block")

        // The next pairing doesn't inherit this one's permission.
        sent = []
        feature.pairingEnded()
        precondition(sent == [.offered(false)] && !option.isOn && !HostOption("controls", defaults: defaults).isOn)
        option.isOn = true

        // The pointer, here and on another display.
        mac.pointer = CGPoint(x: 208, y: 208)
        items = try await find(nil, nil)
        precondition(items[0].name == "Delete")
        mac.pointer = CGPoint(x: -20, y: 208)
        answer = try await ask(.find(id: id, displayID: 1, x: nil, y: nil))
        precondition(answer == .pointerElsewhere(id: id))

        // Global points, whatever the arrangement or pixel scale.
        mac.displays[2] = CGRect(x: -1_440, y: -200, width: 1_440, height: 900)
        let left = Element(kAXButtonRole, "Left", CGRect(x: -1_400, y: -100, width: 20, height: 20))
        left.parent = window
        window.children.append(left)
        window.change(frame: CGRect(x: -1_440, y: -200, width: 3_000, height: 1_200))
        items = try await find((-1_390 + 1_440) / 1_440, (-90 + 200) / 900.0, display: 2)
        precondition(items.map(\.name) == ["Left"])
        precondition(abs(items[0].x * 1_440 - 40) < 1e-6 && abs(items[0].y * 900 - 100) < 1e-6)
        precondition(ControlFinder<Element>.usable("  ") == nil)
    }

    /// From a tap on a zoomed picture to the display and back, within a point.
    static func layout() {
        let canvas = CGSize(width: 2_880, height: 1_800)
        for (zoom, offset) in [(1, .zero), (2.5, CGPoint(x: 140, y: -60)), (4, CGPoint(x: -300, y: 200))] as [(CGFloat, CGPoint)] {
            let view = TouchViewport(bounds: CGRect(x: 0, y: 0, width: 390, height: 500), canvas: canvas, zoom: zoom, offset: offset)
            let display = CGSize(width: 1_440, height: 900)
            let tap = CGPoint(x: 120, y: 260)
            let point = view.canvasPoint(tap)
            let global = CGPoint(x: point.x / canvas.width * display.width, y: point.y / canvas.height * display.height)
            let back = view.viewPoint(CGPoint(x: global.x / display.width * canvas.width, y: global.y / display.height * canvas.height))
            precondition(hypot(back.x - tap.x, back.y - tap.y) < 0.01)
        }
        // Nine tiny neighbours still get numbers a finger can tell apart.
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 244)
        let tiny = (0..<9).map { CGRect(x: 180 + $0 % 3 * 5, y: 120 + $0 / 3 * 5, width: 4, height: 4) }
        for controls in [tiny, tiny.map { $0.offsetBy(dx: 190, dy: 110) }, tiny.map { $0.offsetBy(dx: -178, dy: -118) }] {
            let centers = NearbyBadges.centers(for: controls, in: bounds)
            precondition(centers.count == 9)
            for (index, center) in centers.enumerated() {
                precondition(bounds.contains(CGRect(x: center.x - 17, y: center.y - 17, width: 34, height: 34)))
                for other in centers.dropFirst(index + 1) {
                    precondition(hypot(center.x - other.x, center.y - other.y) >= 34, "numbers overlap")
                }
            }
        }
        precondition(NearbyBadges.centers(for: tiny, in: .zero).count == 9)
    }
}
