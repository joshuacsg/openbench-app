// The viewer's side of menu search, selection steps and nearby controls. No
// link and no Mac: requests are captured and answers are written by hand.
import Foundation

@main
@MainActor
private enum MacAccessViewerTests {
    static func main() async throws {
        try await menus()
        try await selection()
        try await controls()
        acting()
        print("Viewer accessibility feature checks passed")
    }

    /// Only these wait for a Mac that takes input. Looking and letting go never do.
    static func acting() {
        let id = UUID()
        precondition(MenuSearchMessage.Request.run(id: id, token: id).acts && !MenuSearchMessage.Request.search(id: id, query: "x").acts)
        precondition(TextSelectionMessage.Request.adjust(id: id, token: id, sequence: 1, edge: .end, unit: .word, forward: true).acts)
        precondition(!TextSelectionMessage.Request.begin(id: id).acts && !TextSelectionMessage.Request.end(token: id).acts)
        precondition(NearbyControlsMessage.Request.press(id: id, token: id).acts)
        precondition(!NearbyControlsMessage.Request.find(id: id, displayID: 1, x: nil, y: nil).acts)
    }

    static func data<Value: Encodable>(_ value: Value) throws -> Data { try JSONEncoder().encode(value) }

    static func menus() async throws {
        let model = ViewerMenuSearch(patience: .milliseconds(120), freshness: .milliseconds(400))
        var sent: [MenuSearchMessage.Request] = []
        var linked = true
        model.connect { sent.append($0); return linked }
        // Nothing is asked before the Mac offers the search.
        await model.search("close", app: "org.example.Editor", delay: .zero)
        precondition(sent.isEmpty && model.phase == .idle)
        model.receive(try data(MenuSearchMessage.Reply.offered(true)))
        // The Mac is attached again, but there is no picture yet.
        await model.search("close", app: "org.example.Editor", delay: .zero)
        precondition(sent.isEmpty && model.phase == .idle, "searched without a picture")
        model.live = true
        await model.search("c", app: "org.example.Editor", delay: .zero)
        precondition(sent.isEmpty && model.phase == .idle)
        await model.search("close", app: "org.example.Editor", delay: .zero)
        guard case .search(let first, "close")? = sent.last else { preconditionFailure() }
        precondition(model.phase == .searching)
        await model.search("close w", app: "org.example.Editor", delay: .zero)
        guard case .search(let second, "close w")? = sent.last else { preconditionFailure() }
        let item = MenuSearchMessage.Item(token: UUID(), path: ["File", "Close"], enabled: true, curated: false)
        let off = MenuSearchMessage.Item(token: UUID(), path: ["File", "Save"], enabled: false, curated: false)
        func results(_ id: UUID, _ items: [MenuSearchMessage.Item]) throws -> Data {
            try data(MenuSearchMessage.Reply.results(id: id, bundleID: "org.example.Editor", items: items, truncated: false))
        }
        // The answer to an older search is dropped.
        model.receive(try results(first, [off]))
        precondition(model.phase == .searching)
        model.receive(try results(second, [item, off]))
        precondition(model.phase == .results([item, off], truncated: false))
        // The same text for the same app isn't searched twice, a new app is.
        await model.search("close w", app: "org.example.Editor", delay: .zero)
        precondition(sent.count == 2)

        model.run(off)
        precondition(sent.count == 2 && !model.running)
        model.run(item)
        model.run(item)
        guard case .run(let run, item.token)? = sent.last, sent.count == 3 else { preconditionFailure("ran twice") }
        model.receive(try data(MenuSearchMessage.Reply.ran(id: UUID(), outcome: .done)))
        precondition(model.running)
        model.receive(try data(MenuSearchMessage.Reply.ran(id: run, outcome: .stale)))
        precondition(!model.running && model.note != nil)
        // It looks the menus up again, because each result works once.
        guard case .search(let third, "close w")? = sent.last, sent.count == 4 else { preconditionFailure() }
        model.receive(try results(third, [item]))
        // No answer to a press is reported, never retried.
        model.run(item)
        let presses = sent.count
        try await Task.sleep(for: .milliseconds(300))
        precondition(!model.running && sent.count == presses + 1)
        guard case .search? = sent.last else { preconditionFailure("retried a press") }

        await model.search("close w", app: "org.example.Other", delay: .zero)
        try await Task.sleep(for: .milliseconds(300))
        precondition(model.phase == .unavailable)
        model.receive(nil)
        precondition(!model.offered && model.phase == .idle && model.note == nil)
        model.receive(try data(MenuSearchMessage.Reply.offered(true)))
        // Old results are asked for again when the list is opened later.
        await model.search("save", app: "org.example.Editor", delay: .zero)
        let searches = sent.count
        await model.search("save", app: "org.example.Editor", delay: .zero)
        precondition(sent.count == searches)
        try await Task.sleep(for: .milliseconds(450))
        await model.search("save", app: "org.example.Editor", delay: .zero)
        precondition(sent.count == searches + 1)
        // The picture stops while results are listed. Nothing can run until it is back.
        guard case .search(let last, _)? = sent.last else { preconditionFailure() }
        model.receive(try results(last, [item]))
        model.live = false
        precondition(model.phase == .idle)
        let quiet = sent.count
        model.run(item)
        await model.search("save", app: "org.example.Editor", delay: .zero)
        precondition(sent.count == quiet && !model.running, "ran without a picture")
        // It stops during a search's short wait.
        model.live = true
        let typed = Task { await model.search("open", app: "org.example.Editor", delay: .milliseconds(60)) }
        try await Task.sleep(for: .milliseconds(10))
        model.live = false
        await typed.value
        precondition(sent.count == quiet, "searched after the picture stopped")
        model.live = true
        linked = false
        await model.search("close", app: "org.example.Editor", delay: .zero)
        precondition(model.phase == .unavailable)
        model.receive(try data(MenuSearchMessage.Reply.offered(false)))
        precondition(!model.offered && model.phase == .idle)
    }

    static func selection() async throws {
        let model = SelectionAdjuster(patience: .milliseconds(100))
        var sent: [TextSelectionMessage.Request] = []
        model.connect { sent.append($0); return true }
        let token = UUID()
        func answer(_ outcome: TextSelectionMessage.Outcome, _ sequence: Int, count: Int?, token: UUID?) throws {
            let id: UUID
            switch sent.last {
            case .begin(let value): id = value
            case .adjust(let value, _, _, _, _, _): id = value
            default: preconditionFailure("nothing to answer")
            }
            model.receive(try data(TextSelectionMessage.State(id: id, token: token, sequence: sequence, count: count,
                                                              outcome: outcome)))
        }
        model.open()
        precondition(sent.count == 1 && model.waiting && !model.ready && model.edge == .end)
        model.step(.word, forward: true)
        precondition(sent.count == 1)
        try answer(.ready, 0, count: 24, token: token)
        precondition(model.ready && model.count == 24)
        // A held button sends one step per answer.
        for _ in 0..<5 { model.step(.character, forward: true) }
        guard sent.count == 2, case .adjust(_, token, 1, .end, .character, true)? = sent.last else { preconditionFailure() }
        try answer(.moved, 1, count: 25, token: token)
        model.edge = .start
        model.step(.word, forward: false)
        guard case .adjust(_, token, 2, .start, .word, false)? = sent.last else { preconditionFailure() }
        try answer(.limit, 2, count: 25, token: token)
        precondition(model.limits == 1 && model.ready && model.count == 25)
        model.step(.word, forward: false)
        try answer(.selectionChanged, 3, count: 7, token: token)
        precondition(model.count == 7 && model.note != nil && !model.status.isEmpty)
        // A button that is still held repeats. The new selection stays as it is.
        let held = sent.count
        for _ in 0..<5 { model.step(.word, forward: false) }
        precondition(sent.count == held && !model.ready && model.changed, "a held button moved the new selection")
        model.resume()
        precondition(model.ready && !model.changed && model.note == nil && sent.count == held)
        model.step(.word, forward: false)
        guard case .adjust(_, token, 4, .start, .word, false)? = sent.last else { preconditionFailure() }
        try answer(.fieldChanged, 4, count: nil, token: nil)
        precondition(!model.ready && model.note != nil && model.isOpen)
        let before = sent.count
        model.step(.word, forward: false)
        precondition(sent.count == before)
        model.begin()
        try answer(.noSelection, 0, count: 0, token: nil)
        precondition(!model.ready && model.note != nil)
        // The Mac never answers.
        model.begin()
        try await Task.sleep(for: .milliseconds(250))
        precondition(!model.waiting && !model.ready && model.note != nil)
        model.begin()
        try answer(.ready, 0, count: nil, token: token)
        precondition(model.ready && !model.status.isEmpty)
        // The link drops. No step is left to send later.
        model.receive(nil)
        precondition(!model.isOpen && !model.ready && !model.waiting)
        let total = sent.count
        model.step(.word, forward: true)
        precondition(sent.count == total)
        model.open()
        try answer(.ready, 0, count: 1, token: token)
        model.close()
        guard case .end(token)? = sent.last else { preconditionFailure("the Mac was not told") }
    }

    static func controls() async throws {
        let model = NearbyControlsPicker(patience: .milliseconds(100), life: .milliseconds(200))
        var sent: [NearbyControlsMessage.Request] = []
        model.connect { sent.append($0); return true }
        model.receive(try data(NearbyControlsMessage.Reply.offered(true)))
        precondition(model.offered)
        model.tap(CGPoint(x: 0.5, y: 0.5))
        precondition(sent.isEmpty)
        model.arm(displayID: 7)
        // A tap beside the picture isn't a lookup.
        model.tap(CGPoint(x: 1.2, y: 0.5))
        precondition(sent.isEmpty && model.phase == .armed)
        model.tap(CGPoint(x: 0.25, y: 0.75))
        model.tap(CGPoint(x: 0.3, y: 0.75))
        guard sent.count == 1, case .find(let first, 7, 0.25, 0.75)? = sent.last else { preconditionFailure("armed twice") }
        let item = NearbyControlsMessage.Item(token: UUID(), name: "Reload", kind: .button, x: 0.2, y: 0.7, w: 0.01, h: 0.01)
        func found(_ id: UUID, _ items: [NearbyControlsMessage.Item]) throws -> Data {
            try data(NearbyControlsMessage.Reply.found(id: id, items: items, unlisted: 1, truncated: false))
        }
        model.receive(try found(UUID(), [item]))
        precondition(model.phase == .searching)
        model.receive(try found(first, Array(repeating: item, count: 12)))
        guard case .listed(let list) = model.phase, list.items.count == 9 else { preconditionFailure() }
        model.press(item)
        model.press(item)
        guard sent.count == 2, case .press(let press, item.token)? = sent.last else { preconditionFailure("pressed twice") }
        precondition(model.phase == .pressing)
        model.receive(try data(NearbyControlsMessage.Reply.pressed(id: press, outcome: .done)))
        precondition(model.phase == .idle && model.target == nil)

        model.listNearPointer(displayID: 7)
        guard case .find(let pointer, 7, nil, nil)? = sent.last else { preconditionFailure() }
        model.receive(try found(pointer, [item]))
        try await Task.sleep(for: .milliseconds(450))
        guard case .note = model.phase else { preconditionFailure("the list never expired") }
        let count = sent.count
        model.press(item)
        precondition(sent.count == count)
        // No answer to a press is reported, never retried.
        model.arm(displayID: 7)
        model.tap(CGPoint(x: 0.5, y: 0.5))
        guard case .find(let again, _, _, _)? = sent.last else { preconditionFailure() }
        model.receive(try found(again, [item]))
        model.press(item)
        let presses = sent.count
        try await Task.sleep(for: .milliseconds(300))
        guard case .note = model.phase, sent.count == presses else { preconditionFailure() }
        model.arm(displayID: 7)
        model.receive(nil)
        precondition(model.phase == .idle && !model.offered)
        model.receive(try data(NearbyControlsMessage.Reply.offered(true)))
        model.arm(displayID: 7)
        model.receive(try data(NearbyControlsMessage.Reply.offered(false)))
        precondition(model.phase == .idle)
    }
}
