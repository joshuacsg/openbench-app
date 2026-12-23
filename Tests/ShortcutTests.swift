// Offline, in-memory only. No viewer, remote session, or defaults writes.
// d=$(mktemp -d) && swiftc -parse-as-library -module-cache-path "$d/cache" Shared/InputManager.swift iOS/CommandPalette.swift Tests/ShortcutTests.swift -o "$d/check" && "$d/check"
import Foundation

@main
@MainActor
private enum ShortcutTests {
    static let safari = "com.apple.Safari"
    static let zoom = ["View", "Zoom", "Zoom In"]
    static let find = ["Edit", "Find", "Find…"]
    static let copy = ViewerShortcut.keys("Copy selection", [.init("c")])
    static let sequence = ViewerShortcut.keys("Three steps", [.init("a"), .init("c", 9), .init("v", 12)])

    static func main() async throws {
        presets()
        validation()
        try favorites()
        refresh()
        recorder()
        try recording()
        await execution()
        await refusals()
        print("Shortcut checks passed")
    }

    static func presets() {
        for preset in ShortcutPreset.allCases {
            let manual = ShortcutContext(bundle: "", manual: preset, paths: [zoom])
            precondition(manual.preset == preset && manual.scope == preset.rawValue)
            precondition(manual.menu.isEmpty, "Manual selection cannot grant menu access")
            precondition(manual.suggestions.allSatisfy(\.valid))
            precondition(manual.inline(ShortcutLibrary()).count == 3)
            if preset != .general {
                precondition(!preset.suggestions.isEmpty)
                precondition(ShortcutPreset.selected(bundle: preset.rawValue, manual: .general) == preset)
            }
        }
        precondition(ShortcutPreset.selected(bundle: "COM.APPLE.SAFARI", manual: .terminal) == .safari)
        precondition(ShortcutPreset.selected(bundle: "com.microsoft.edgemac", manual: .notes) == .chrome)
        let unknown = ShortcutContext(bundle: "org.example.Editor", manual: .xcode, paths: [])
        precondition(unknown.preset == .general && unknown.scope == "org.example.Editor")
        precondition(unknown.suggestions == ShortcutPreset.essentials)
        precondition(ShortcutPreset.safari.suggestions.first?.detail() == "⌘L")
        precondition(ShortcutPreset.xcode.suggestions.first?.detail() == "⌘B")
        precondition(ShortcutPreset.code.suggestions.first?.detail() == "⇧⌘P")
        precondition(ShortcutPreset.finder.suggestions.first?.detail() == "⇧⌘G")
    }

    static func validation() {
        for steps: [ShortcutStep] in [
            [], Array(repeating: .init("b"), count: 4), [.init("a", 0)], [.init("a", 16)],
            [.init("a"), .init("multi-character input")], [.init("MissionControl")], [.init("\n")]
        ] {
            precondition(!ViewerShortcut.keys("Invalid", steps).valid)
        }
        precondition(!ViewerShortcut.keys(" \t", [.init("x")]).valid)
        precondition(!ViewerShortcut.keys(String(repeating: "x", count: 61), [.init("x")]).valid)
        precondition(ShortcutStep("ArrowLeft", 15).description(spoken: false) == "⌃⌥⇧⌘←")
        precondition(sequence.valid && sequence.matches("three ⌘V"))
        let menu = ViewerShortcut.menuItems([
            zoom, ["View"], [], ["View", ""], ["View", "  "], ["View", "A\nB"],
            ["View", String(repeating: "é", count: 33)], ["a", "b", "c", "d"], find, zoom
        ], bundle: safari)
        precondition(menu == [.menu(zoom, bundle: safari), .menu(find, bundle: safari)])
        precondition(menu[0].matches("IN view zoo") && !menu[0].matches("zoom out"))
        precondition(menu[1].matches("edit find") && menu[1].detail() == "Edit › Find")
        precondition(!menu[0].available(in: [.menu(zoom, bundle: "other")]))
    }

    static func favorites() throws {
        var machine = ShortcutLibrary()
        machine.manual = .safari
        let menu = ViewerShortcut.menu(zoom, bundle: safari)
        machine.save(menu, in: "")
        machine.save(menu, in: "other")
        machine.save(.keys("Broken", []), in: "")
        precondition(machine.favorites("").isEmpty && machine.favorites("other").isEmpty)
        machine.save(copy, in: "")
        machine.save(sequence, in: "")
        machine.save(copy, in: "")
        machine.save(menu, in: safari)
        machine.save(sequence, in: safari)
        machine.save(copy, in: "other")
        precondition(machine.favorites("") == [copy, sequence])
        machine.move(IndexSet(integer: 0), to: 2, in: safari)
        precondition(machine.favorites(safari) == [sequence, menu])
        machine.move(IndexSet(integer: 1), to: 0, in: "")
        precondition(machine.favorites("") == [sequence, copy])
        let active = ShortcutContext(bundle: safari, manual: .notes, paths: [zoom])
        precondition(active.inline(machine).map(\.item) == [sequence, menu, copy])
        let offline = ShortcutContext(bundle: "", manual: machine.manual, paths: [zoom])
        precondition(offline.inline(machine).map(\.item) == [sequence, copy, offline.suggestions[0]])
        machine.save(copy, in: safari, replacing: sequence)
        precondition(machine.favorites(safari) == [copy, menu])
        machine.remove(copy, from: safari)
        precondition(machine.favorites(safari) == [menu] && machine.favorites("other") == [copy])
        precondition(machine.favorites("") == [sequence, copy])
        let data = try JSONEncoder().encode(machine)
        let records = [ShortcutLibrary.storageKey("Mac A"): data]
        precondition(ShortcutLibrary(data: records[ShortcutLibrary.storageKey("Mac A")]!) == machine)
        precondition(records[ShortcutLibrary.storageKey("Mac B")] == nil)
        precondition(ShortcutLibrary(data: Data([0xff])) == ShortcutLibrary())
    }

    static func recorder() {
        let before = [ShortcutStep("x", 2), ShortcutStep("Tab", 9)]
        var recorder = ShortcutRecorder(replacing: before)
        precondition(recorder.press("Meta", modifiers: 0) == .modifier && recorder.pending == 8 && recorder.steps.isEmpty)
        precondition(recorder.press("k", modifiers: 8) == .stored(.init("k")))
        for _ in 0..<10 { precondition(recorder.press("k", modifiers: 8) == .ignored, "Key repeat counts once") }
        recorder.release("k")
        recorder.release("Meta")
        precondition(recorder.pending == 0)
        // Command can swallow the key-up. Lifting it still frees the key.
        precondition(recorder.press("p", modifiers: 9) == .stored(.init("p", 9)))
        recorder.release("Shift")
        precondition(recorder.press("F5", modifiers: 4) == .stored(.init("F5", 4)) && recorder.full)
        precondition(recorder.press("a", modifiers: 8) == .ignored, "Only \(ShortcutStep.limit) steps fit")
        precondition(recorder.steps == [.init("k", 8), .init("p", 9), .init("F5", 4)] && recorder.result == recorder.steps)

        for key in ShortcutStep.keys {
            for modifiers in UInt16(1)...15 {
                var one = ShortcutRecorder(replacing: before)
                let name = key == "Space" ? " " : key
                precondition(one.press(name, modifiers: modifiers) == .stored(.init(key, modifiers)))
                precondition(one.steps.allSatisfy(\.valid) && one.steps.count == 1)
            }
            var plain = ShortcutRecorder(replacing: before)
            precondition(plain.press(key, modifiers: 0) == .needsModifier && plain.result == before)
        }
        var rejected = ShortcutRecorder(replacing: before)
        for name in ["é", "あ", "", "MissionControl", "ß"] {
            precondition(rejected.press(name, modifiers: 8) == .unsupported, name)
        }
        precondition(rejected.press("K", modifiers: 9) == .stored(.init("k", 9)), "Caps Lock")
    }

    static func recording() throws {
        // The viewer's own route. Recording must leave it silent.
        let viewer = InputManager()
        var sent = 0
        viewer.sendControl = { _ in sent += 1 }
        let recording = ShortcutRecording()
        let before = [ShortcutStep("c")]
        var saved: [ShortcutStep]?
        recording.press("k", modifiers: 8)
        precondition(recording.recorder == nil, "Nothing records before it is started")

        // The on-screen Mac keys go through the same recorder.
        recording.start(replacing: before) { saved = $0 }
        recording.keys.keyDown("k", modifiers: 8)
        recording.keys.keyUp("k", modifiers: 8)
        recording.keys.textInput("a")
        precondition(recording.last == .needsModifier && recording.recorder?.steps == [.init("k")])
        recording.keys.textInput("A")
        precondition(recording.recorder?.steps == [.init("k"), .init("a", 1)] && saved == nil)
        recording.press("F5", modifiers: 4)
        precondition(saved == [.init("k"), .init("a", 1), .init("F5", 4)] && recording.recorder == nil, "Ends when full")
        recording.keys.keyDown("z", modifiers: 8)
        precondition(recording.recorder == nil && recording.keys.sendControl == nil)

        saved = nil
        recording.start(replacing: before) { saved = $0 }
        recording.press("k", modifiers: 8)
        recording.cancel()
        precondition(saved == nil && recording.recorder == nil, "Cancel leaves the draft alone")
        recording.start(replacing: before) { saved = $0 }
        recording.press("Shift", modifiers: 0)
        recording.stop()
        precondition(saved == before, "Nothing recorded restores the steps")
        recording.start(replacing: before) { saved = $0 }
        recording.press(" ", modifiers: 8)
        recording.stop()
        let item = ViewerShortcut.keys("Search", saved!)
        precondition(item == .keys("Search", [.init("Space")]) && item.valid)
        let decoded = try JSONDecoder().decode(ViewerShortcut.self, from: JSONEncoder().encode(item))
        precondition(decoded == item)
        precondition(sent == 0, "Nothing reached the Mac")
        precondition(ShortcutPreset.essentials.contains { if case .keys(_, [.init("Space")]) = $0 { true } else { false } })
    }

    static func refresh() {
        let input = InputManager()
        let closed = ShortcutSession(host: "A", bundle: "", scope: "", input: ObjectIdentifier(input),
                                     connected: true, presented: false)
        var open = closed
        open.presented = true
        precondition(open.needsRefresh(after: closed))
        precondition(!open.needsRefresh(after: open) && !closed.needsRefresh(after: open))
        var manual = open
        manual.scope = safari
        precondition(manual != open && !manual.needsRefresh(after: open))
        var paired = manual
        paired.bundle = safari
        precondition(paired.needsRefresh(after: manual))
        precondition(!paired.needsRefresh(after: paired))
        var offline = paired
        offline.connected = false
        precondition(!offline.needsRefresh(after: paired))
        precondition(paired.needsRefresh(after: offline))
        var other = paired
        other.host = "B"
        precondition(other.needsRefresh(after: paired))
        other.presented = false
        other.bundle = "org.example.Editor"
        precondition(other.needsRefresh(after: paired))
    }

    static func execution() async {
        let input = InputManager()
        var edges: [String] = []
        input.sendControl = { message in
            guard case .keyEvent(let key, let mask, let down) = message else {
                preconditionFailure("Only key events are permitted")
            }
            edges.append("\(down ? "+" : "-")\(key)/\(mask)")
        }
        let runner = ShortcutRunner()
        let menu = ViewerShortcut.menu(zoom, bundle: safari)
        var calls: [ViewerShortcut] = []
        func run(_ item: ViewerShortcut, connected: Bool = true, listing: [ViewerShortcut] = []) {
            runner.run(item, connected: connected, menu: listing, input: input) {
                calls.append(.menu($0, bundle: $1))
            }
        }
        run(copy, connected: false)
        run(.keys("Invalid", [.init("c"), .init("invalid")]))
        run(menu, connected: false, listing: [menu])
        run(menu, listing: [.menu(zoom, bundle: "other")])
        run(menu)
        precondition(edges.isEmpty && calls.isEmpty)
        run(menu, listing: [menu])
        precondition(calls == [menu] && edges.isEmpty)
        run(sequence)
        precondition(edges == ["+a/8", "-a/8"])
        runner.cancel()
        input.cancelPendingControls()
        run(sequence)
        run(copy) // Supersede an in-flight sequence.
        try? await Task.sleep(for: .milliseconds(450))
        // InputManager intentionally retries releases. Count presses separately.
        precondition(edges.filter { $0.hasPrefix("+") } == ["+a/8", "+a/8", "+c/8"])
        edges.removeAll()
        run(sequence)
        try? await Task.sleep(for: .milliseconds(600))
        precondition(edges.filter { $0.hasPrefix("+") } == ["+a/8", "+c/9", "+v/12"])
        for (index, edge) in edges.enumerated() where edge.hasPrefix("+") {
            precondition(edges[index + 1] == "-" + edge.dropFirst())
        }
        precondition(calls == [menu])

        // The Mac's layout moves A to Q and has no V: send all of it or none.
        input.cancelPendingControls()
        edges.removeAll()
        var refused = 0
        input.layoutKey = { key, mask in key == "v" ? nil : (key == "a" ? "q" : key, mask) }
        input.onUnavailableShortcut = { refused += 1 }
        run(sequence)
        try? await Task.sleep(for: .milliseconds(450))
        precondition(edges.isEmpty && refused == 1)
        run(.keys("Two", [.init("a"), .init("c")]))
        try? await Task.sleep(for: .milliseconds(250))
        precondition(edges.filter { $0.hasPrefix("+") } == ["+q/8", "+c/8"] && refused == 1)

        // The preflight succeeded, but the Mac changed layouts after the first
        // step. A missing key must end the sequence before the final paste.
        input.cancelPendingControls()
        edges.removeAll()
        input.layoutKey = { ($0, $1) }
        run(sequence)
        input.layoutKey = { key, mask in key == "c" ? nil : (key, mask) }
        try? await Task.sleep(for: .milliseconds(700))
        precondition(edges.filter { $0.hasPrefix("+") } == ["+a/8"] && refused == 2,
                     "A shortcut continued after its key disappeared: \(edges)")
    }

    /// The gate refuses one step and is open again for the next. What is left of
    /// the sequence must stay unsent, whichever step it was.
    static func refusals() async {
        let input = InputManager()
        let runner = ShortcutRunner()
        var gate = InputGate()
        var tries = 0, refused = 0
        var accepted: [String] = [], released: [String] = [], elsewhere: [String] = []
        func connect() {
            input.route { message in
                guard case .keyEvent(let key, _, let down) = message else {
                    preconditionFailure("Only key events are permitted")
                }
                if down { tries += 1 }
                let open = !down || tries != refused
                guard gate.admits(message, open: open, at: ProcessInfo.processInfo.systemUptime) else { return false }
                if down { accepted.append(key) } else { released.append(key) }
                return true
            }
        }
        func play(refusing step: Int) {
            (tries, refused, accepted, released) = (0, step, [], [])
            runner.run(sequence, connected: true, menu: [], input: input) { _, _ in preconditionFailure() }
        }
        connect()
        for (step, sent) in [(1, []), (2, ["a"]), (3, ["a", "c"])] {
            play(refusing: step)
            try? await Task.sleep(for: .milliseconds(900))
            precondition(tries == step && accepted == sent, "Step \(step) was refused, then \(accepted) of \(tries) went out")
            precondition(Set(released).isSuperset(of: sent), "An accepted step stayed down")
        }
        // The next tap on the shortcut starts over and is complete.
        play(refusing: 0)
        for _ in 0..<100 where accepted.count < 3 { try? await Task.sleep(for: .milliseconds(50)) }
        precondition(accepted == ["a", "c", "v"], "\(accepted)")

        // Input moves to another display's connection between two steps.
        play(refusing: 0)
        input.route { message in
            if case .keyEvent(let key, _, true) = message { elsewhere.append(key) }
            return true
        }
        try? await Task.sleep(for: .milliseconds(900))
        precondition(accepted == ["a"] && elsewhere.isEmpty, "The rest went to another destination: \(elsewhere)")

        input.sendControl = nil
        precondition(!input.tapKey("a", modifiers: 8), "Nothing takes a key without a destination")
    }
}
