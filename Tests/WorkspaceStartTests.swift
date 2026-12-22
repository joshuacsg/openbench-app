import Foundation

@main
private struct WorkspaceStartTests {
    typealias Conditions = WorkspaceStart.Conditions
    static let start = ContinuousClock.now
    static let shape = AdaptiveRequest(size: CGSize(width: 390, height: 700), longEdge: 1280, followsViewport: true)!
    static let turned = AdaptiveRequest(size: CGSize(width: 844, height: 285), longEdge: 1280, followsViewport: true)!
    static let good = Conditions(streaming: true, ready: true, supported: true, request: shape)

    static func change(_ value: Conditions, _ body: (inout Conditions) -> Void) -> Conditions {
        var copy = value
        body(&copy)
        return copy
    }

    /// Runs the machine as the app does: on every change and whenever it asks.
    static func run(_ steps: [(Int, Conditions)], armed: Bool = true, until end: Int = 40_000,
                    each: (inout WorkspaceStart, Int) -> Void = { _, _ in }) -> (sent: [(at: Int, AdaptiveRequest)], WorkspaceStart) {
        var machine = WorkspaceStart()
        if armed { machine.arm() }
        var sent: [(at: Int, AdaptiveRequest)] = []
        var current = Conditions()
        var next = 0
        for time in stride(from: 0, through: end, by: 50) {
            let now = start + .milliseconds(time)
            each(&machine, time)
            var changed = false
            while next < steps.count, steps[next].0 <= time { current = steps[next].1; next += 1; changed = true }
            guard changed || machine.due.map({ now >= $0 }) == true else { continue }
            if let request = machine.update(current, at: now) { sent.append((time, request)) }
            // The app sleeps until then, so a time in the past would never let go.
            precondition(machine.due.map { $0 > now } ?? true, "due has already passed at \(time)")
        }
        return (sent, machine)
    }

    static func main() {
        let loading = change(good) { $0.ready = false; $0.supported = false }
        // Companion first, then the layout. Layout first, then the companion. Slow.
        let readyFirst = run([(0, change(good) { $0.request = nil }), (900, good)])
        precondition(readyFirst.sent.map(\.at) == [1200] && readyFirst.sent[0].1 == shape)
        precondition(run([(0, loading), (2000, good)]).sent.map(\.at) == [2000])
        precondition(run([(0, loading), (9900, good)]).sent.map(\.at) == [9900])
        // Rotation while layout settles: wait, and send the last shape only.
        let settling = run([(0, good), (200, change(good) { $0.request = turned }), (400, good),
                            (600, change(good) { $0.request = turned })])
        precondition(settling.sent.count == 1 && settling.sent[0].at == 900 && settling.sent[0].1 == turned)

        // The restart it causes, a retry and another trip never start a second.
        let off = change(good) { $0.streaming = false; $0.ready = false; $0.present = true }
        let done = change(good) { $0.present = true; $0.settled = true }
        let whole = run([(0, good), (500, off), (3000, change(done) { $0.settled = false }), (3500, done),
                         (6000, change(good) { $0.settled = true }), (8000, off), (9000, good)])
        precondition(whole.sent.map(\.at) == [300] && whole.1.phase == .done && !whole.1.pending)
        // Refused by the Mac: over after one try.
        let refused = run([(0, good), (500, change(good) { $0.settled = true }), (700, good)])
        precondition(refused.sent.count == 1 && refused.1.phase == .done)
        // Sent, but the picture never returns: stop saying it is on the way.
        let lost = run([(0, good), (500, off)])
        precondition(lost.sent.count == 1 && lost.1.phase == .done)

        func none(_ why: String, _ steps: [(Int, Conditions)], armed: Bool = true,
                  each: (inout WorkspaceStart, Int) -> Void = { _, _ in }) {
            let result = run(steps, armed: armed, each: each)
            precondition(result.sent.isEmpty, why)
            precondition(!result.1.pending, "\(why): still pending")
        }
        none("setting off", [(0, good)], armed: false)
        none("retry before the start", [(0, loading), (400, change(loading) { $0.streaming = false }), (900, good)])
        none("deadline", [(0, loading), (10_000, good)])
        none("never paired", [(0, loading)])
        none("monitor attached", [(0, change(good) { $0.monitorAttached = true; $0.request = nil }), (900, good)])
        none("unsupported", [(0, change(good) { $0.supported = false }), (900, good)])
        none("already there", [(0, change(good) { $0.present = true }), (900, good)])
        for time in [0, 100, 250] {
            none("skip, input or background at \(time)", [(0, good), (1000, good)]) { machine, now in
                if now == time { machine.cancel(); machine.arm() }
            }
        }
        inputs()
        wakes(loading)
        print("Workspace start passed three orders, settling, wake-ups, one start per connection and refusals")
    }

    /// Follows the clock exactly, as DisplayGuide does, without a companion.
    static func wakes(_ loading: Conditions) {
        var machine = WorkspaceStart()
        machine.arm()
        var updates = 1
        _ = machine.update(loading, at: start)
        while let due = machine.due, updates < 10 {
            updates += 1
            _ = machine.update(loading, at: due)
        }
        precondition(updates == 2 && machine.phase == .done, "\(updates) updates while the companion is not ready")
    }

    static func inputs() {
        let work: [ControlMessage] = [.mouseMove(x: 1, y: 1, absolute: true), .mouseButton(button: 0, pressed: true),
                                      .keyEvent(key: "a", modifiers: 0, pressed: true), .textInput(text: "a"),
                                      .mouseScroll(dx: 0, dy: 1), .executePasteShortcut]
        precondition(work.allSatisfy(\.isWork))
        let automatic: [ControlMessage] = [.mouseButton(button: 0, pressed: false), .setActiveDisplay(displayId: 2),
                                           .keyEvent(key: "a", modifiers: 0, pressed: false), .setVideoPaused(paused: false),
                                           .clipboardSync(text: "copied"), .ping(nonce: 1)]
        precondition(!automatic.contains(where: \.isWork))
    }
}
