// Real Accessibility calls against real AppKit controls in a child process that
// this test owns. The child never activates or takes focus, and only its own
// process ID is ever read or acted on. SKIPs without Accessibility permission,
// which is never requested here.
//
// Not covered: which app and window are in front (MacCommands.target), and the
// system-wide hit test. Both need an app the person is using.
import AppKit
import ApplicationServices

@MainActor private final class Child: NSObject, NSApplicationDelegate {
    static let text = "one two 👨‍👩‍👧‍👦 café 🇸🇬🇯🇵 مرحبا بالعالم"
    let input = NSTextView(frame: NSRect(x: 10, y: 60, width: 380, height: 60))
    var button: NSButton!
    var item: NSMenuItem!

    @objc func pressed(_ sender: Any) { say("pressed button") }
    @objc func chosen(_ sender: Any) { say("chose menu item") }
    func say(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            menu.autoenablesItems = false
            items.forEach(menu.addItem)
            entry.submenu = menu
            bar.addItem(entry)
        }
        func plain(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(chosen), keyEquivalent: "")
            item.target = self
            return item
        }
        item = plain("Löschen")
        let off = plain("Duplizieren")
        off.isEnabled = false
        menu("Programm", [plain("Über Probe")])
        menu("Ablage", [plain("Neu"), item, .separator(), off])
        menu("Darstellung", [plain("Lineal"), plain("Lineal")])
        app.mainMenu = bar

        // Behind everything, almost clear, and off to one side.
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 400, height: 130), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        button = NSButton(title: "Reload", target: self, action: #selector(pressed))
        button.frame = NSRect(x: 10, y: 10, width: 90, height: 30)
        let other = NSButton(title: "Share", target: self, action: #selector(pressed))
        other.frame = NSRect(x: 110, y: 10, width: 90, height: 30)
        let secret = NSSecureTextField(string: "SENTINEL-4711")
        secret.frame = NSRect(x: 210, y: 10, width: 90, height: 24)
        input.string = Self.text
        input.setSelectedRange((Self.text as NSString).range(of: "two"))
        for view in [button!, other, secret, input] as [NSView] { window.contentView!.addSubview(view) }
        window.makeFirstResponder(input)
        window.orderBack(nil)

        FileHandle.standardInput.readabilityHandler = { handle in
            let data = handle.availableData
            guard let line = String(data: data, encoding: .utf8), !data.isEmpty else { exit(0) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for command in line.split(separator: "\n") {
                        switch command {
                        case "rename": self.button.title = "Delete"; self.item.title = "Alles löschen"
                        case "text": self.say(self.input.string == Self.text ? "same" : "different")
                        case "range":
                            let range = self.input.selectedRange()
                            self.say("\(range.location) \(range.length) \(app.isActive) \(window.isKeyWindow)")
                        default: exit(0)
                        }
                        if command == "rename" { self.say("renamed") }
                    }
                }
            }
        }
        // Only once the run loop turns: before that the app can't answer anyone.
        DispatchQueue.main.async { MainActor.assumeIsolated { self.say("ready") } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 40) { exit(0) }
        app.run()
    }
}

@MainActor private final class Probe {
    let process = Process()
    private let input = Pipe(), output = Pipe()
    private var buffer = ""
    var pid: pid_t { process.processIdentifier }

    init() throws {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["child"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let handle = output.fileHandleForReading
        _ = fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK)
    }

    func line(within seconds: Double = 10) async -> String? {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while true {
            if let newline = buffer.firstIndex(of: "\n") {
                defer { buffer.removeSubrange(...newline) }
                return String(buffer[..<newline])
            }
            var bytes = [UInt8](repeating: 0, count: 4_096)
            let count = read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if count > 0 { buffer += String(decoding: bytes.prefix(count), as: UTF8.self) }
            else if ContinuousClock.now >= end { return nil }
            else { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    func ask(_ command: String) async -> String? {
        input.fileHandleForWriting.write(Data((command + "\n").utf8))
        return await line()
    }
}

@main
@MainActor
private enum MacAccessLiveTests {
    private static var child: Child?

    static func main() async throws {
        if CommandLine.arguments.count > 1 {
            child = Child()
            child?.run()
            return
        }
        guard AXIsProcessTrusted() else {
            print("SKIP live Accessibility checks: this shell has no Accessibility permission")
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        let probe = try Probe()
        defer { probe.process.terminate() }
        guard await probe.line() == "ready" else { preconditionFailure("the child process did not start") }
        try await menus(probe)
        try await selection(probe)
        try await controls(probe)
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier != probe.pid)
        if front?.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            print("  note: the person switched apps during this run")
        }
        print("Live Accessibility checks passed")
    }

    static func menus(_ probe: Probe) async throws {
        let ax = MacAX(milliseconds: 20_000, messageTimeout: 5)
        let bar = try ax.menuBar(pid: probe.pid)
        let clock = ContinuousClock.now
        let found = ax.menus().entries(in: bar)
        print("  walked the menus in \(clock.duration(to: .now))")
        precondition(!found.truncated)
        // The system adds the Apple menu in front, which is skipped, and names
        // the app's own menu after the process. The two equal titles are left out.
        let first = try ax.children(bar, limit: 64)[0]
        let name = try ax.string(first, kAXTitleAttribute)
        precondition(name == "Apple", name)
        precondition(found.entries.dropFirst().map(\.path.count) == [2, 2, 2] && found.entries[0].path[1] == "Über Probe")
        precondition(Array(found.entries.dropFirst()) == [.init(path: ["Ablage", "Neu"], enabled: true),
                                       .init(path: ["Ablage", "Löschen"], enabled: true),
                                       .init(path: ["Ablage", "Duplizieren"], enabled: false)], "\(found.entries)")
        let path = MenuQuery.best(found.entries, for: "loschen")[0].path
        let outcome = try ax.menus().run(path, in: bar, current: { true }, press: { ax.press($0) })
        precondition(outcome == .done, "\(outcome)")
        let said = await probe.line()
        precondition(said == "chose menu item")
        let refused = try ax.menus().run(["Ablage", "Duplizieren"], in: bar, current: { true }, press: { ax.press($0) })
        let elsewhere = try ax.menus().run(path, in: bar, current: { false }, press: { ax.press($0) })
        precondition(refused == .stale && elsewhere == .stale)
        print("  ran one real menu item once")
    }

    static func element(_ role: String, _ probe: Probe) throws -> (window: AXUIElement, node: AXUIElement) {
        let ax = MacAX(milliseconds: 20_000, messageTimeout: 5)
        let window = try ax.element(ax.application(pid: probe.pid), kAXFocusedWindowAttribute)
        var queue = try ax.children(window, limit: 64)
        while !queue.isEmpty {
            let node = queue.removeFirst()
            if try ax.string(node, kAXRoleAttribute) == role { return (window, node) }
            queue += (try? ax.children(node, limit: 64)) ?? []
        }
        preconditionFailure("no \(role)")
    }

    static func selection(_ probe: Probe) async throws {
        let (window, node) = try element(kAXTextAreaRole, probe)
        // This checks what the calls do. A busy Mac must not fail it, so the
        // limits on each message are wider than in the host.
        func patient() -> MacAX { MacAX(milliseconds: 20_000, messageTimeout: 5) }
        let ax = patient()
        _ = try ax.application(pid: probe.pid)
        let plain = try ax.isTextField(node, in: MacElement(ref: window))
        let secure = try ax.isTextField(element(kAXTextFieldRole, probe).node, in: MacElement(ref: window))
        precondition(plain && !secure)

        let live = TextSelection.Access.live
        let app = NSRunningApplication(processIdentifier: probe.pid)!
        let field = TextSelection.Field(place: MacPlace(app: app, bundleID: "probe", window: .init(ref: window)),
                                        element: .init(ref: node))
        // The live set refuses, because the child is never in front.
        precondition(!live.select(field, NSRange(location: 0, length: 3)))
        var access = live
        access.field = { field }
        access.read = { try? patient().selection($0.element.ref, pid: $0.place.pid) }
        access.text = { try? patient().text($0.element.ref, $1, pid: $0.place.pid) }
        access.select = { (try? patient().select($0.element.ref, $1, pid: $0.place.pid)) == true }
        let feature = TextSelection(access: access, budget: .seconds(20))
        var sent: [TextSelectionMessage.State] = []
        feature.attach { sent.append($0) }
        func ask(_ request: TextSelectionMessage.Request) async throws -> TextSelectionMessage.State {
            sent = []
            feature.receive(try JSONEncoder().encode(request))
            for _ in 0..<4_000 where sent.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            return sent[0]
        }
        let text = Child.text as NSString
        let begun = try await ask(.begin(id: UUID()))
        precondition(begun.outcome == .ready && begun.count == 3, "\(begun)")
        let steps: [(TextSelectionMessage.Edge, TextSelectionMessage.Unit, Bool, String)] = [
            (.start, .word, false, "one two"), (.end, .character, true, "one two "),
            (.end, .character, true, "one two 👨‍👩‍👧‍👦"), (.end, .word, true, "one two 👨‍👩‍👧‍👦 café"),
            (.end, .character, true, "one two 👨‍👩‍👧‍👦 café "), (.end, .character, true, "one two 👨‍👩‍👧‍👦 café 🇸🇬"),
            (.start, .word, true, "two 👨‍👩‍👧‍👦 café 🇸🇬"), (.end, .word, true, "two 👨‍👩‍👧‍👦 café 🇸🇬🇯🇵"),
            (.end, .word, true, "two 👨‍👩‍👧‍👦 café 🇸🇬🇯🇵 مرحبا"), (.end, .character, true, "two 👨‍👩‍👧‍👦 café 🇸🇬🇯🇵 مرحبا ")
        ]
        for (index, step) in steps.enumerated() {
            let state = try await ask(.adjust(id: UUID(), token: begun.token!, sequence: index + 1, edge: step.0,
                                              unit: step.1, forward: step.2))
            let wanted = text.range(of: step.3)
            let said = await probe.ask("range")
            precondition(state.outcome == .moved && state.count == step.3.count
                         && said == "\(wanted.location) \(wanted.length) false false", "\(step): \(state) \(said ?? "")")
        }
        let same = await probe.ask("text")
        precondition(same == "same")
        print("  \(steps.count) steps in a real text view, text unchanged, never active")
    }

    static func controls(_ probe: Probe) async throws {
        let (window, node) = try element(kAXButtonRole, probe)
        let ax = MacAX(milliseconds: 20_000, messageTimeout: 5)
        let live = try ax.controls(pid: probe.pid, window: .init(ref: window))
        let frame = try live.facts(node).frame!
        let center = CGPoint(x: frame.midX, y: frame.midY)
        // The system's own hit test sees whatever covers the child, or nothing,
        // because its window ignores the pointer. Then nothing is listed.
        let covered = try live.find(near: center)
        precondition(covered == nil)
        // Go on with the real elements and frames, and a hit test made of them.
        let finder = ControlFinder<AXUIElement>(
            facts: live.facts, parent: live.parent, children: live.children, pressable: live.pressable, same: live.same,
            hit: { point in
                try ax.children(window, limit: 64).first { try live.facts($0).frame?.contains(point) == true }
            })
        guard let found = try finder.find(near: center) else { preconditionFailure("nothing found") }
        precondition(found.controls.map(\.name).prefix(2) == ["Reload", "Share"], "\(found.controls.map(\.name))")
        precondition(found.controls.allSatisfy { !"\($0.facts)".contains("SENTINEL") })
        let first = found.controls[0]
        let ready = try finder.reachable(first.node, was: first.facts)
        precondition(ready)
        let outcome = try finder.press(first.node, was: first.facts, current: { true }, perform: { ax.press($0) })
        precondition(outcome == .done)
        let said = await probe.line()
        precondition(said == "pressed button")
        // A second later the same button means something else.
        let renamed = await probe.ask("rename")
        precondition(renamed == "renamed")
        let changed = try finder.press(first.node, was: first.facts, current: { true }, perform: { ax.press($0) })
        let gone = try finder.reachable(first.node, was: first.facts)
        precondition(changed == .changed && !gone)
        let quiet = await probe.line(within: 0.3)
        precondition(quiet == nil)
        print("  pressed one real button once, and refused it after a rename")
    }
}
