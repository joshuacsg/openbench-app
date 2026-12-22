// The Mac's features and the viewer's models, joined by the real encrypted link
// on loopback. Only the Mac's apps are synthetic.
import AppKit
import ApplicationServices
import Network

@MainActor private final class Editor {
    var range = NSRange(location: 4, length: 3)
    let text = "one two three"
    var commands: [[String]] = []
    var pressed: [String] = []
    let place = MacPlace(app: .current, bundleID: "org.example.Editor",
                         window: MacElement(ref: AXUIElementCreateApplication(41)))
}

@MainActor private final class Features {
    let all: [(name: String, feature: any HostFeature)]
    init(_ all: [(name: String, feature: any HostFeature)]) { self.all = all }
}

@main
@MainActor
private enum MacAccessLinkTests {
    static func main() async throws {
        let suite = "fastport.link.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let menuOption = HostOption("menus", defaults: defaults), controlOption = HostOption("controls", defaults: defaults)
        let editor = Editor()
        let field = TextSelection.Field(place: editor.place, element: MacElement(ref: AXUIElementCreateApplication(42)))
        let features = Features([
            (MenuSearch.name, MenuSearch(access: .init(trusted: { true }, place: { editor.place }, entries: { _, _ in
                ([.init(path: ["File", "Close"], enabled: true), .init(path: ["Edit", "Copy"], enabled: true)], false)
            }, run: { _, path in editor.commands.append(path); return .done }), option: menuOption)),
            (TextSelection.name, TextSelection(access: .init(trusted: { true }, field: { field }, read: { _ in
                .init(range: editor.range, length: editor.text.utf16.count, adjustable: true)
            }, text: { (editor.text as NSString).substring(with: $1) }, select: { editor.range = $1; return true },
               pause: {}), budget: .seconds(5))),
            (NearbyControls.name, NearbyControls(access: .init(trusted: { true }, place: { editor.place }, display: { id in
                id == 7 ? CGRect(x: 0, y: 0, width: 1_000, height: 500) : nil
            }, pointer: { nil }, find: { _, point, _ in
                let frame = CGRect(x: point.x, y: point.y, width: 20, height: 10)
                return .init(controls: [.init(element: MacElement(ref: AXUIElementCreateApplication(43)), name: "Reload", kind: .button,
                                              facts: ControlFacts(role: kAXButtonRole, subrole: nil, name: "Reload", enabled: true,
                                                                  protected: false, frame: frame), frame: frame)],
                             unlisted: 0, truncated: false)
            }, press: { _, control, _ in editor.pressed.append(control.name); return .done }), option: controlOption))
        ])
        // As on a Mac: consent is given before or after the viewer attaches.
        menuOption.isOn = true

        let key = CompanionKey(Data(repeating: 9, count: CompanionKey.byteCount))!
        let parameters = CompanionLink.parameters(key: key)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        var host: CompanionLink?
        listener.newConnectionHandler = { connection in
            MainActor.assumeIsolated {
                let link = CompanionLink(connection)
                host = link
                link.onMessage = { message in
                    guard case .feature(let name, let payload) = message else { return }
                    features.all.first { $0.name == name }?.feature.receive(payload)
                }
                link.onReady = { [weak link] in
                    for entry in features.all { entry.feature.attached(HostFeatureReply(name: entry.name, link: link)) }
                }
                link.onClose = { for entry in features.all { entry.feature.detached() } }
                link.start()
            }
        }
        var listening = false
        listener.stateUpdateHandler = { state in if case .ready = state { MainActor.assumeIsolated { listening = true } } }
        listener.start(queue: .main)
        defer { listener.cancel() }
        try await eventually { listening && listener.port != nil }

        let menus = ViewerMenuSearch(), selection = SelectionAdjuster(), controls = NearbyControlsPicker()
        let options = CompanionLink.parameters(key: key)
        options.requiredInterfaceType = .loopback
        let viewer = CompanionLink(NWConnection(host: "127.0.0.1", port: listener.port!, using: options))
        func send<Value: Encodable>(_ value: Value, _ name: String) -> Bool {
            guard viewer.ready, let payload = try? JSONEncoder().encode(value) else { return false }
            viewer.send(.feature(name: name, payload: payload))
            return true
        }
        menus.connect { send($0, MenuSearch.name) }
        selection.connect { send($0, TextSelection.name) }
        controls.connect { send($0, NearbyControls.name) }
        func deliver(_ name: String, _ payload: Data?) {
            switch name {
            case MenuSearch.name: menus.receive(payload)
            case TextSelection.name: selection.receive(payload)
            default: controls.receive(payload)
            }
        }
        viewer.onMessage = { if case .feature(let name, let payload) = $0 { deliver(name, payload) } }
        viewer.onClose = { for entry in features.all { deliver(entry.name, nil) } }
        viewer.start()

        try await eventually { menus.offered }
        precondition(!controls.offered)
        controlOption.isOn = true
        try await eventually { controls.offered }

        menus.live = true
        await menus.search("clo", app: "org.example.Editor", delay: .zero)
        try await eventually { if case .results = menus.phase { true } else { false } }
        guard case .results(let items, false) = menus.phase, items.map(\.path) == [["File", "Close"]] else { preconditionFailure() }
        menus.run(items[0])
        try await eventually { !menus.running }
        precondition(editor.commands == [["File", "Close"]])

        selection.open()
        try await eventually { selection.ready }
        precondition(selection.count == 3)
        selection.step(.word, forward: true)
        try await eventually { !selection.waiting }
        precondition(editor.range == NSRange(location: 4, length: 9) && selection.count == 9)

        controls.arm(displayID: 7)
        controls.tap(CGPoint(x: 0.5, y: 0.5))
        try await eventually { if case .listed = controls.phase { true } else { false } }
        guard case .listed(let list) = controls.phase, list.items.count == 1,
              list.items[0].x == 0.5, list.items[0].w == 0.02 else { preconditionFailure() }
        controls.press(list.items[0])
        try await eventually { controls.phase == .idle }
        precondition(editor.pressed == ["Reload"])

        // Withdrawing consent reaches an attached viewer, and a lost link closes everything.
        menuOption.isOn = false
        try await eventually { !menus.offered }
        host?.close()
        try await eventually { !controls.offered && !selection.isOpen && !selection.ready }
        print("Accessibility features passed over the encrypted loopback link")
    }

    static func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Loopback timed out")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
