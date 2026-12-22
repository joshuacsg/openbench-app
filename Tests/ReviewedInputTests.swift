// Synthetic targets only. The live adapter compiles here, but the only part that
// runs builds key events and reads them back. None is posted, and there is no
// Accessibility request, pasteboard or pairing.
import Combine
import CoreGraphics
import Foundation

/// A Mac with several fields. Text lands in whatever has the focus when it is
/// posted, so a wrong check shows up as text in the wrong place.
@MainActor
private final class FakeMac {
    struct Field: Hashable { var app = "TextEdit", window = 1, focus = 1, document = "Notes.txt" }
    var front: Field? = Field()
    var closed: Set<Field> = []
    var secure = false
    var trusted = true
    var text: [Field: String] = [:]
    var returns: [Field: Int] = [:]
    var events = 0
    var checks = 0
    var pauses = 0
    var accepts = true
    var onCheck: ((Int) -> Void)?
    var onPause: ((Int) -> Void)?

    var typer: ReviewedTyper<Field> { ReviewedTyper(
        check: { [unowned self] target in
            checks += 1
            onCheck?(checks)
            if !trusted { return .permission }
            if secure { return .secure }
            if closed.contains(target) { return .targetLost }
            return front == target ? nil : .changed
        },
        post: { [unowned self] chunk, target in
            precondition(chunk.utf16.count <= 20 && !chunk.isEmpty)
            guard accepts else { return false }
            events += 1
            text[front ?? target, default: ""] += chunk
            return true
        },
        pressReturn: { [unowned self] target in
            guard accepts else { return false }
            events += 1
            returns[front ?? target, default: 0] += 1
            text[front ?? target, default: ""] += "\n"
            return true
        },
        pause: { [unowned self] _ in
            pauses += 1
            onPause?(pauses)
            await Task.yield()
        }) }
}

@main
private enum ReviewedInputTests {
    static let original = FakeMac.Field()
    static let other = FakeMac.Field(app: "Terminal", window: 9, focus: 9, document: "")

    @MainActor static func main() async throws {
        pieces()
        keyEvents()
        await sends()
        await cancelled()
        try await feature()
        await revoked()
        print("Reviewed input passed (100 synthetic sends, focus theft, secure, graphemes, duplicates, detach, revoke)")
    }

    @MainActor static func pieces() {
        typealias Typer = ReviewedTyper<Int>
        func joined(_ text: String) -> String {
            Typer.pieces(text).map { if case .text(let part, _) = $0 { part } else { "\n" } }.joined()
        }
        // A combining mark and an emoji sequence that straddle unit 20.
        let family = "👩🏽‍👩🏽‍👧🏽‍👦🏽"
        precondition(family.utf16.count == 19)
        for text in [String(repeating: "a", count: 19) + "e\u{301}z", "abc" + family + family + "é",
                     String(repeating: "👋🏽", count: 30), "台北の天気 — naïve",
                     "a" + String(repeating: "\u{301}", count: 45) + "b"] {
            precondition(joined(text).utf16.elementsEqual(text.utf16))
            let counts = Typer.pieces(text).map { if case .text(_, let count) = $0 { count } else { 1 } }
            precondition(counts.reduce(0, +) == text.count)
            for case .text(let part, let count) in Typer.pieces(text) {
                precondition(part.utf16.count <= 20 && (count == 0 || count == part.count || part.count == 1))
            }
        }
        // Graphemes stay whole whenever one fits an event.
        for case .text(let part, _) in Typer.pieces(String(repeating: "x", count: 18) + "👋🏽" + family) {
            precondition(["xxxxxxxxxxxxxxxxxx", "👋🏽", family].contains(part))
        }
        precondition(Typer.pieces("a\r\nb\rc\nd\te") == [
            .text("a", characters: 1), .lineBreak, .text("b", characters: 1), .lineBreak,
            .text("c", characters: 1), .lineBreak, .text("d", characters: 1),
            .text("\t", characters: 1), .text("e", characters: 1)])

        precondition(ReviewedInput.canType("tab\tand\r\nlines") && ReviewedInput.canType(String(repeating: "a", count: 1_100)))
        for bad in ["", "\u{1B}[31m", "a\0b", "a\u{7F}", "a\u{85}", String(repeating: "a", count: 1_101)] {
            precondition(!ReviewedInput.canType(bad))
        }
    }

    @MainActor static func keyEvents() {
        for text in ["01234567890123456789", "a", "👩🏽‍👩🏽‍👧🏽‍👦🏽", "é e\u{301} 台北", "\n", "\t"] {
            guard let events = ReviewedTarget.events(for: text) else { preconditionFailure("no events") }
            precondition(events.map(\.type) == [.keyDown, .keyUp] && events.allSatisfy { $0.flags.isEmpty })
            let key: Int64 = text == "\n" ? 36 : text == "\t" ? 48 : 0
            for event in events {
                precondition(event.getIntegerValueField(.keyboardEventKeycode) == key)
                var length = 0
                var units = [UniChar](repeating: 0, count: 40)
                event.keyboardGetUnicodeString(maxStringLength: 40, actualStringLength: &length, unicodeString: &units)
                if key == 0 { precondition(Array(units.prefix(length)) == Array(text.utf16), "\(length) units") }
            }
        }
    }

    /// 100 sends of 5 chunks, 50 with Return. The focus moves at every point a
    /// real switch could be seen: before the send, between chunks, before Return.
    @MainActor static func sends() async {
        let draft = String(repeating: "0123456789 naïve 👋🏽 ", count: 5)
        let bytes = Array(draft.utf8)
        let chunks = ReviewedTyper<Int>.pieces(draft).count
        var misplaced = 0, lateReturns = 0, complete = 0, refused = 0, stopped = 0, held = 0
        for index in 0..<100 {
            let mac = FakeMac()
            let wantsReturn = index.isMultiple(of: 2)
            // 0: no theft. 1: before the send. 2: after the text. Then one per chunk.
            let moment = (index / 2) % (chunks + 2)
            let thief = index.isMultiple(of: 3) ? FakeMac.Field(focus: 2) : index % 3 == 1 ? other : nil
            if moment == 1 { mac.front = thief }
            mac.onPause = { if moment >= 2, $0 == moment - 1 { mac.front = thief } }
            let result = await mac.typer.type(draft, returnKey: wantsReturn, into: original)
            misplaced += mac.text.filter { $0.key != original }.values.joined().count
            lateReturns += mac.returns.filter { $0.key != original }.values.reduce(0, +)
            precondition(Array(draft.utf8) == bytes)
            let landed = (mac.text[original] ?? "").replacingOccurrences(of: "\n", with: "")
            precondition(draft.hasPrefix(landed) && result.total == draft.count)
            precondition(result.typed == landed.count)
            switch result.outcome {
            case .typed: complete += 1; precondition(landed == draft && !wantsReturn && mac.returns.isEmpty)
            case .typedWithReturn: complete += 1; precondition(landed == draft && mac.returns == [original: 1])
            case .typedNoReturn: held += 1; precondition(landed == draft && wantsReturn && mac.returns.isEmpty)
            case .stopped: stopped += 1; precondition(landed != draft && !landed.isEmpty && mac.returns.isEmpty)
            case .refused(.changed): refused += 1; precondition(landed.isEmpty && mac.events == 0)
            case .refused: preconditionFailure("unexpected refusal")
            }
        }
        precondition(misplaced == 0 && lateReturns == 0)
        precondition(complete > 0 && refused > 0 && stopped > 0 && held > 0 && complete + refused + stopped + held == 100)
        print("  100 sends: \(complete) complete, \(refused) refused, \(stopped) stopped, \(held) without Return, 0 misplaced characters, 0 late Returns")

        // Every Return is checked, including one that a line break asks for.
        let lines = FakeMac()
        lines.onCheck = { if $0 == 4 { lines.front = other } } // a, break, b, break
        let result = await lines.typer.type("a\r\nb\r\nc", returnKey: true, into: original)
        precondition(result == .init(outcome: .stopped, typed: 3, total: 5))
        precondition(lines.returns == [original: 1] && lines.text == [original: "a\nb"])

        for (prepare, expected) in [
            ({ $0.closed = [original] }, .targetLost), ({ $0.secure = true }, .secure),
            ({ $0.trusted = false }, .permission), ({ $0.front = nil }, .changed),
            ({ $0.front?.document = "Other.txt" }, .changed)
        ] as [((FakeMac) -> Void, ReviewedInput.Refusal)] {
            let mac = FakeMac()
            prepare(mac)
            let result = await mac.typer.type("secret", returnKey: true, into: original)
            precondition(result == .init(outcome: .refused(expected), typed: 0, total: 6) && mac.events == 0)
        }
        let password = FakeMac()
        password.onPause = { if $0 == 1 { password.secure = true } }
        let partial = await password.typer.type(String(repeating: "a", count: 41), returnKey: true, into: original)
        precondition(partial == .init(outcome: .stopped, typed: 20, total: 41) && password.returns.isEmpty)

        let failing = FakeMac()
        failing.accepts = false
        let failed = await failing.typer.type("a", returnKey: true, into: original)
        precondition(failed == .init(outcome: .stopped, typed: 0, total: 1) && failing.events == 0)
        let invalid = await FakeMac().typer.type("a\u{1B}", returnKey: false, into: original)
        precondition(invalid.outcome == .refused(.invalidText))
    }

    @MainActor static func cancelled() async {
        for stop in [1, 3, 6, 7] { // During the text, after its last chunk, before Return.
            let mac = FakeMac()
            var task: Task<ReviewedInput.Result, Never>?
            mac.onPause = { if $0 == stop { task?.cancel() } }
            let running = Task { await mac.typer.type(String(repeating: "b", count: 120), returnKey: true, into: original) }
            task = running
            let result = await running.value
            precondition(mac.returns.isEmpty && result.typed == min(stop, 6) * 20)
            precondition(result.outcome == (stop < 6 ? .stopped : .typedNoReturn))
        }
    }

    @MainActor
    private final class Desk {
        let mac = FakeMac()
        var clock = ContinuousClock.now
        var replies: [ReviewedInput.Reply] = []
        private(set) var feature: ReviewedInputFeature<FakeMac.Field>!

        init() {
            feature = ReviewedInputFeature(typer: mac.typer, now: { [unowned self] in clock }) { [unowned self] in
                guard let front = mac.front else { return .failure(.init(refusal: .unsupported)) }
                if mac.secure { return .failure(.init(refusal: .secure)) }
                return .success((front, front.app, front.document + "\n" + String(repeating: "x", count: 200)))
            }
        }

        func attach() { feature.attached { [unowned self] in replies.append($0) } }

        /// Through JSON, like a real packet.
        func ask(_ request: ReviewedInput.Request) throws {
            feature.receive(try JSONEncoder().encode(request))
        }

        func bind() throws -> (token: UUID, epoch: UUID) {
            let id = UUID()
            try ask(.bind(id: id))
            guard case .target(id, let epoch, let token?, "TextEdit", let title, nil) = replies.last,
                  title.count == 80, title.hasPrefix("Notes.txt x") else { preconditionFailure("no target") }
            return (token, epoch)
        }

        func result(_ id: UUID) async -> ReviewedInput.Result? {
            for _ in 0..<2_000 {
                for case .result(id, _, let result) in replies { return result }
                await Task.yield()
            }
            return nil
        }
    }

    @MainActor static func feature() async throws {
        let desk = Desk()
        desk.attach()
        let first = try desk.bind()
        let id = UUID()
        let send = ReviewedInput.Request.send(id: id, token: first.token, text: "hello world", returnKey: true)
        try desk.ask(send)
        try desk.ask(send) // Still running.
        let done = await desk.result(id)
        precondition(done == .init(outcome: .typedWithReturn, typed: 11, total: 11))
        let events = desk.mac.events
        try desk.ask(send)
        try desk.ask(.query(id: id))
        precondition(desk.replies.suffix(2) == [.result(id: id, epoch: first.epoch, result: done!),
                                                 .result(id: id, epoch: first.epoch, result: done!)])
        // A target is used up by its send, whatever id the next request has.
        let reuse = UUID()
        try desk.ask(.send(id: reuse, token: first.token, text: "again", returnKey: true))
        let refused = await desk.result(reuse)
        precondition(refused?.outcome == .refused(.targetLost) && desk.mac.events == events)
        // Past the two minutes the record is gone, and the token is still dead.
        desk.clock = desk.clock.advanced(by: .seconds(120))
        try desk.ask(.query(id: id))
        precondition(desk.replies.last == .noRecord(id: id, epoch: first.epoch))
        try desk.ask(send)
        precondition(desk.mac.events == events && desk.mac.text[original] == "hello world\n")

        // A new bind drops the older target.
        let stale = try desk.bind()
        _ = try desk.bind()
        let late = UUID()
        try desk.ask(.send(id: late, token: stale.token, text: "x", returnKey: false))
        let lost = await desk.result(late)
        precondition(lost?.outcome == .refused(.targetLost))

        // Reattaching keeps the record but not the target.
        let before = try desk.bind()
        let cut = UUID()
        desk.mac.pauses = 0
        desk.mac.onPause = { if $0 == 2 { desk.feature.detached() } }
        try desk.ask(.send(id: cut, token: before.token, text: String(repeating: "c", count: 100), returnKey: true))
        let busy = UUID()
        try desk.ask(.bind(id: busy))
        precondition(desk.replies.last == .target(id: busy, epoch: first.epoch, token: nil, appName: "",
                                                  windowTitle: "", reason: .busy))
        let count = desk.replies.count
        for _ in 0..<200 { await Task.yield() }
        precondition(desk.replies.count == count && desk.mac.returns == [original: 1])
        desk.attach()
        try desk.ask(.query(id: cut))
        precondition(desk.replies.last == .result(id: cut, epoch: first.epoch,
                                                  result: .init(outcome: .stopped, typed: 40, total: 100)))
        desk.mac.secure = true
        let hidden = UUID()
        try desk.ask(.bind(id: hidden))
        precondition(desk.replies.last == .target(id: hidden, epoch: first.epoch, token: nil, appName: "",
                                                  windowTitle: "", reason: .secure))
        desk.feature.receive(Data("{\"later\":{}}".utf8)) // From a newer viewer.
    }

    @MainActor static func revoked() async {
        let desk = Desk()
        let access = CurrentValueSubject<Bool, Never>(false)
        desk.feature.clear(whenRevoked: access)
        access.send(true)
        desk.attach()
        guard let bound = try? desk.bind() else { preconditionFailure() }
        let id = UUID()
        desk.mac.onPause = { if $0 == 1 { access.send(false) } }
        try? desk.ask(.send(id: id, token: bound.token, text: String(repeating: "d", count: 90), returnKey: true))
        for _ in 0..<200 { await Task.yield() }
        precondition(desk.mac.text[original]?.count == 20 && desk.mac.returns.isEmpty)
        desk.attach()
        try? desk.ask(.query(id: id))
        guard case .noRecord(id, let epoch) = desk.replies.last, epoch != bound.epoch else {
            preconditionFailure("a revoked record answered")
        }
    }
}
