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
            var place = front
            place?.document = target.document
            return place == target ? nil : .changed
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
        },
        checkStart: { [unowned self] in front?.document == $0.document ? nil : .changed }) }
}

@main
private enum ReviewedInputTests {
    static let original = FakeMac.Field()
    static let other = FakeMac.Field(app: "Terminal", window: 9, focus: 9, document: "")

    @MainActor static func main() async throws {
        pieces()
        keyEvents()
        await sends()
        await documents()
        await cancelled()
        try await feature()
        await revoked()
        try await evicted()
        try await restarted()
        try await expired()
        try await stillTyping()
        try await neverArrived()
        try await repeated()
        try await olderPeers()
        print("Reviewed input passed (100 synthetic sends, focus theft, secure, graphemes, duplicates, detach, revoke, receipts)")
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
        for bad in ["", "\u{1B}[31m", "a\0b", "a\u{7F}", "a\u{85}", String(repeating: "a", count: 1_101),
                    // AppKit runs these as Up, Left, forward delete and its other function keys.
                    "\u{F700}", "\u{F702}", "a\u{F728}b", "ls\t\u{F700}\n", "\u{F7FF}"] {
            precondition(!ReviewedInput.canType(bad))
        }
        // Other private-use characters are text: Powerline, Nerd Font and the Apple logo.
        for good in ["\u{E0A0}", "\u{F6FF}", "\u{F800}", "\u{F8FF}"] { precondition(ReviewedInput.canType(good)) }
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

    /// `cd` in a terminal and live search in a browser change the window's
    /// document. The draft did that itself, so it must not stop there.
    @MainActor static func documents() async {
        let mac = FakeMac()
        mac.onPause = { if $0 == 2 { mac.front?.document = "build" } } // After the first Return.
        let result = await mac.typer.type("cd build\nmake", returnKey: true, into: original)
        precondition(result == .init(outcome: .typedWithReturn, typed: 13, total: 13), "\(result)")
        precondition(mac.text.values.sorted() == ["cd build\n", "make\n"])

        // The window and the field are still compared after that.
        let moved = FakeMac()
        moved.onPause = { if $0 == 2 { moved.front?.document = "build"; moved.front?.window = 2 } }
        let stopped = await moved.typer.type("cd build\nmake", returnKey: true, into: original)
        precondition(stopped == .init(outcome: .stopped, typed: 9, total: 13))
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

        func bind() throws -> (token: UUID, epoch: UUID, binding: Int) {
            let id = UUID()
            try ask(.bind(id: id))
            guard case .target(id, let epoch, let token?, "TextEdit", let title, nil, let binding?) = replies.last,
                  title.count == 80, title.hasPrefix("Notes.txt x") else { preconditionFailure("no target") }
            return (token, epoch, binding)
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
        let send = ReviewedInput.Request.send(id: id, token: first.token, binding: first.binding, text: "hello world",
                                              returnKey: true)
        try desk.ask(send)
        try desk.ask(send) // Still running.
        let done = await desk.result(id)
        precondition(done == .init(outcome: .typedWithReturn, typed: 11, total: 11))
        let events = desk.mac.events
        try desk.ask(send)
        try desk.ask(.query(id: id, binding: first.binding))
        precondition(desk.replies.suffix(2) == [.result(id: id, epoch: first.epoch, result: done!),
                                                 .result(id: id, epoch: first.epoch, result: done!)])
        // A target is used up by its send, whatever id the next request has.
        let reuse = UUID()
        try desk.ask(.send(id: reuse, token: first.token, binding: first.binding, text: "again", returnKey: true))
        let refused = await desk.result(reuse)
        precondition(refused?.outcome == .refused(.targetLost) && desk.mac.events == events)
        // Past the two minutes the record is gone, and the token is still dead.
        desk.clock = desk.clock.advanced(by: .seconds(120))
        try desk.ask(.query(id: id, binding: first.binding))
        precondition(desk.replies.last == .noRecord(id: id, epoch: first.epoch, complete: false))
        try desk.ask(send)
        precondition(desk.mac.events == events && desk.mac.text[original] == "hello world\n")

        // A new bind drops the older target.
        let stale = try desk.bind()
        _ = try desk.bind()
        let late = UUID()
        try desk.ask(.send(id: late, token: stale.token, binding: stale.binding, text: "x", returnKey: false))
        let lost = await desk.result(late)
        precondition(lost?.outcome == .refused(.targetLost))

        // Reattaching keeps the record but not the target.
        let before = try desk.bind()
        let cut = UUID()
        desk.mac.pauses = 0
        desk.mac.onPause = { if $0 == 2 { desk.feature.detached() } }
        try desk.ask(.send(id: cut, token: before.token, binding: before.binding,
                           text: String(repeating: "c", count: 100), returnKey: true))
        let busy = UUID()
        try desk.ask(.bind(id: busy))
        precondition(desk.replies.last == .target(id: busy, epoch: first.epoch, token: nil, appName: "",
                                                  windowTitle: "", reason: .busy, binding: nil))
        let count = desk.replies.count
        for _ in 0..<200 { await Task.yield() }
        precondition(desk.replies.count == count && desk.mac.returns == [original: 1])
        desk.attach()
        try desk.ask(.query(id: cut, binding: before.binding))
        precondition(desk.replies.last == .result(id: cut, epoch: first.epoch,
                                                  result: .init(outcome: .stopped, typed: 40, total: 100)))
        // View only is switched on in the middle: typing stops, the viewer hears
        // how far it got, and the target is gone.
        let blocked = try desk.bind()
        let halted = UUID()
        desk.mac.pauses = 0
        desk.mac.onPause = { if $0 == 2 { desk.feature.controlBlocked() } }
        try desk.ask(.send(id: halted, token: blocked.token, binding: blocked.binding,
                           text: String(repeating: "d", count: 100), returnKey: true))
        let stopped = await desk.result(halted)
        precondition(stopped == .init(outcome: .stopped, typed: 40, total: 100) && desk.mac.returns == [original: 1])
        let waiting = try desk.bind()
        desk.feature.controlBlocked()
        let tooLate = UUID()
        try desk.ask(.send(id: tooLate, token: waiting.token, binding: waiting.binding, text: "x", returnKey: false))
        let gone = await desk.result(tooLate)
        precondition(gone?.outcome == .refused(.targetLost))
        desk.mac.secure = true
        let hidden = UUID()
        try desk.ask(.bind(id: hidden))
        precondition(desk.replies.last == .target(id: hidden, epoch: first.epoch, token: nil, appName: "",
                                                  windowTitle: "", reason: .secure, binding: nil))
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
        try? desk.ask(.send(id: id, token: bound.token, binding: bound.binding,
                            text: String(repeating: "d", count: 90), returnKey: true))
        for _ in 0..<200 { await Task.yield() }
        precondition(desk.mac.text[original]?.count == 20 && desk.mac.returns.isEmpty)
        desk.attach()
        try? desk.ask(.query(id: id, binding: bound.binding))
        guard case .noRecord(id, let epoch, false) = desk.replies.last, epoch != bound.epoch else {
            preconditionFailure("a revoked record answered")
        }
    }

    // MARK: Receipts, through the host feature and the viewer's PendingSubmission

    /// The viewer's side of one send. Its answers pass through JSON as well.
    @MainActor
    private final class Phone {
        let desk: Desk
        var pending = PendingSubmission()
        let sentAt = ContinuousClock.now
        private(set) var id = UUID()
        private(set) var packet: ReviewedInput.Request!

        init(_ desk: Desk) { self.desk = desk }

        /// `arrives` false loses the request on its way to the Mac.
        func send(arrives: Bool = true) throws {
            let target = try desk.bind()
            id = UUID()
            packet = .send(id: id, token: target.token, binding: target.binding, text: "make deploy", returnKey: true)
            pending.sent(id: id, host: "mac", epoch: target.epoch, binding: target.binding, text: "make deploy",
                         returnKey: true, now: sentAt)
            if arrives { try desk.ask(packet) }
        }

        func loseLink() {
            desk.feature.detached()
            pending.detached()
            precondition(pending.unresolved)
        }

        /// Reattaches and asks once, like the viewer does.
        @discardableResult
        func recover(from mac: Desk? = nil, after elapsed: Duration = .seconds(20)) throws -> PendingSubmission.State? {
            let mac = mac ?? desk
            mac.attach()
            guard let question = pending.question(host: "mac") else { preconditionFailure("nothing to ask") }
            let heard = mac.replies.count
            try mac.ask(question)
            for reply in mac.replies.dropFirst(heard) { try hear(reply, after: elapsed) }
            return pending.item?.state
        }

        func hear(_ reply: ReviewedInput.Reply, after elapsed: Duration = .seconds(20)) throws {
            switch try JSONDecoder().decode(ReviewedInput.Reply.self, from: JSONEncoder().encode(reply)) {
            case .target: break
            case .result(let id, let epoch, let result): pending.result(id, epoch: epoch, result)
            case .noRecord(let id, let epoch, let complete):
                pending.noRecord(id, epoch: epoch, complete: complete, now: sentAt.advanced(by: elapsed))
            }
        }
    }

    static let delivered = ReviewedInput.Result(outcome: .typedWithReturn, typed: 11, total: 11)

    /// One draft typed with Return, whose answer the viewer never got.
    @MainActor private static func unanswered() async throws -> Phone {
        let desk = Desk()
        desk.attach()
        let phone = Phone(desk)
        try phone.send()
        let result = await desk.result(phone.id)
        precondition(result == delivered)
        phone.loseLink()
        desk.attach()
        return phone
    }

    @MainActor private static func others(_ count: Int, on desk: Desk) async throws {
        for _ in 0..<count {
            let other = Phone(desk)
            try other.send()
            let result = await desk.result(other.id)
            precondition(result == delivered)
        }
    }

    @MainActor static func evicted() async throws {
        let kept = try await unanswered()
        try await others(7, on: kept.desk)
        let exact = try kept.recover()
        precondition(exact == .known(delivered))

        // The ninth record pushes out the first. That isn't "not received".
        let lost = try await unanswered()
        try await others(8, on: lost.desk)
        var state = try lost.recover()
        precondition(state == .unknown, "a typed draft was reported as \(String(describing: state))")

        // Refusals take up records too: a stale target, then an earlier draft still being typed.
        let refused = try await unanswered()
        let stale = try refused.desk.bind()
        _ = try refused.desk.bind()
        for _ in 0..<8 {
            let id = UUID()
            try refused.desk.ask(.send(id: id, token: stale.token, binding: stale.binding, text: "x", returnKey: true))
            precondition(refused.desk.replies.last == .result(id: id, epoch: stale.epoch,
                                                              result: .init(outcome: .refused(.targetLost), total: 1)))
        }
        state = try refused.recover()
        precondition(state == .unknown)

        let busy = try await unanswered()
        let running = Phone(busy.desk)
        try running.send()
        for _ in 0..<8 {
            guard case .send(_, let token, let binding, _, _) = running.packet else { preconditionFailure() }
            let id = UUID()
            try busy.desk.ask(.send(id: id, token: token, binding: binding, text: "x", returnKey: true))
            guard case .result(id, _, .init(outcome: .refused(.busy), total: 1)) = busy.desk.replies.last else {
                preconditionFailure("not busy")
            }
        }
        state = try busy.recover()
        precondition(state == .unknown)
        let finished = await busy.desk.result(running.id)
        precondition(finished == delivered)

        // However many drafts, the Mac keeps eight outcomes and no text.
        try await others(40, on: lost.desk)
        guard let records = Mirror(reflecting: lost.desk.feature!).descendant("records") else { preconditionFailure() }
        var kinds = ""
        dump(records, to: &kinds)
        precondition(Mirror(reflecting: records).children.count == 8 && !kinds.contains("make deploy"))
    }

    @MainActor static func restarted() async throws {
        // A new host process has the same binding numbers and an empty, complete history.
        let phone = try await unanswered()
        let other = Desk()
        other.attach()
        _ = try other.bind()
        var state = try phone.recover(from: other)
        guard case .noRecord(phone.id, _, true) = other.replies.last else { preconditionFailure("no answer") }
        precondition(state == .unknown)

        let revoked = try await unanswered()
        revoked.desk.feature.forget()
        state = try revoked.recover()
        precondition(state == .unknown)
        _ = try revoked.desk.bind()
        state = try revoked.recover()
        precondition(state == .unknown)
    }

    @MainActor static func expired() async throws {
        // The Mac's two minutes end while the viewer still counts 89 seconds.
        let phone = try await unanswered()
        phone.desk.clock = phone.desk.clock.advanced(by: .seconds(120))
        var state = try phone.recover(after: .seconds(89))
        precondition(state == .unknown, "an expired record was reported as \(String(describing: state))")

        let kept = try await unanswered()
        kept.desk.clock = kept.desk.clock.advanced(by: .milliseconds(119_999))
        state = try kept.recover(after: .seconds(119))
        precondition(state == .known(delivered)) // An exact record counts however late it is.

        // Too late to conclude anything from a missing record.
        let late = Phone(Desk())
        late.desk.attach()
        try late.send(arrives: false)
        late.loseLink()
        state = try late.recover(after: .seconds(90))
        guard case .noRecord(late.id, _, true) = late.desk.replies.last else { preconditionFailure("no answer") }
        precondition(state == .unknown)
    }

    @MainActor static func stillTyping() async throws {
        let desk = Desk()
        desk.attach()
        let phone = Phone(desk)
        try phone.send()
        phone.pending.timedOut(phone.id)
        // Even with a list that no longer reaches back this far, a running send
        // gets its result and never a "no record".
        let state = try phone.recover()
        precondition(state == .unknown && desk.replies.count == 1)
        let result = await desk.result(phone.id)
        precondition(result == delivered && desk.replies.count == 2)
        try phone.hear(desk.replies[1])
        precondition(phone.pending.item?.state == .known(delivered))

        let cut = Phone(desk)
        try cut.send()
        await Task.yield()
        cut.loseLink()
        let waiting = try cut.recover()
        precondition(waiting == .unknown)
        guard let partial = await desk.result(cut.id) else { preconditionFailure("no result") }
        try cut.hear(desk.replies.last!)
        precondition(partial.outcome != .typedWithReturn && cut.pending.item?.state == .known(partial))
    }

    @MainActor static func neverArrived() async throws {
        let first = Phone(Desk())
        first.desk.attach()
        try first.send(arrives: false)
        first.loseLink()
        var state = try first.recover()
        precondition(state == .notReceived && first.desk.mac.events == 0)

        // Still provable after older records are gone, by number and by age.
        for age in [Duration.zero, .seconds(120)] {
            let desk = Desk()
            desk.attach()
            try await others(9, on: desk)
            desk.clock = desk.clock.advanced(by: age)
            let phone = Phone(desk)
            try phone.send(arrives: false)
            phone.loseLink()
            state = try phone.recover()
            precondition(state == .notReceived)
        }

        // Later drafts don't hide it until one of their records is discarded.
        let desk = Desk()
        desk.attach()
        let phone = Phone(desk)
        try phone.send(arrives: false)
        phone.loseLink()
        desk.attach()
        try await others(8, on: desk)
        state = try phone.recover()
        precondition(state == .notReceived)
        phone.pending = PendingSubmission()
        try phone.send(arrives: false)
        phone.loseLink()
        desk.attach()
        try await others(9, on: desk)
        state = try phone.recover()
        precondition(state == .unknown)
    }

    /// The target is used up by its first send, so losing the record of an id
    /// doesn't let the same packet type again.
    @MainActor static func repeated() async throws {
        let desk = Desk()
        desk.attach()
        var phones: [Phone] = []
        for index in 0..<30 {
            let phone = Phone(desk)
            // Every third one is refused, which must use up its target as well.
            if index % 3 == 2 { desk.mac.trusted = false }
            try phone.send()
            let result = await desk.result(phone.id)
            precondition(result?.outcome == (index % 3 == 2 ? .refused(.permission) : .typedWithReturn))
            desk.mac.trusted = true
            phones.append(phone)
        }
        let events = desk.mac.events
        for round in 0..<2 {
            // With no target bound, and then with someone else's.
            let bound = round == 1 ? try desk.bind() : nil
            for (index, phone) in phones.enumerated() {
                let heard = desk.replies.count
                try desk.ask(phone.packet)
                for _ in 0..<50 { await Task.yield() }
                // The recorded answer, or none. Never a refusal for a draft that was typed.
                precondition(desk.replies.count == heard + (index < 22 ? 0 : 1))
                if index >= 22, index % 3 != 2 {
                    precondition(desk.replies.last == .result(id: phone.id, epoch: phone.pending.item!.epoch!, result: delivered))
                }
            }
            precondition(desk.mac.events == events, "a repeated packet typed again")
            if let bound {
                let id = UUID()
                try desk.ask(.send(id: id, token: bound.token, binding: bound.binding, text: "ok", returnKey: false))
                let result = await desk.result(id)
                precondition(result?.outcome == .typed) // Repeats didn't cost anyone their target.
            }
        }

        // The query after such a repeat still doesn't claim a refusal.
        let phone = try await unanswered()
        try await others(8, on: phone.desk)
        try phone.desk.ask(phone.packet)
        let state = try phone.recover()
        precondition(state == .unknown)
    }

    /// A peer from before `binding` and `complete`, or after them.
    @MainActor static func olderPeers() async throws {
        func reply(_ json: String) throws -> ReviewedInput.Reply {
            try JSONDecoder().decode(ReviewedInput.Reply.self, from: Data(json.utf8))
        }
        let phone = try await unanswered()
        let epoch = phone.pending.item!.epoch!
        let bare = try reply("{\"noRecord\":{\"id\":\"\(phone.id)\",\"epoch\":\"\(epoch)\"}}")
        precondition(bare == .noRecord(id: phone.id, epoch: epoch, complete: nil))
        for answer in [bare, try reply("{\"noRecord\":{\"id\":\"\(phone.id)\",\"epoch\":\"\(epoch)\",\"complete\":false,\"later\":1}}")] {
            try phone.hear(answer)
            precondition(phone.pending.unresolved)
        }
        let token = UUID()
        let target = try reply("{\"target\":{\"id\":\"\(token)\",\"epoch\":\"\(epoch)\",\"token\":\"\(token)\",\"appName\":\"A\",\"windowTitle\":\"\"}}")
        precondition(target == .target(id: token, epoch: epoch, token: token, appName: "A", windowTitle: "",
                                       reason: nil, binding: nil))

        // An older viewer takes any `noRecord` for "not received", so it gets
        // the exact result or nothing.
        let heard = phone.desk.replies.count
        phone.desk.feature.receive(Data("{\"query\":{\"id\":\"\(UUID())\"}}".utf8))
        precondition(phone.desk.replies.count == heard)
        phone.desk.feature.receive(Data("{\"query\":{\"id\":\"\(phone.id)\"}}".utf8))
        precondition(phone.desk.replies.last == .result(id: phone.id, epoch: epoch, result: delivered))
        // It can still type into the target it has.
        let bound = try phone.desk.bind()
        let id = UUID()
        phone.desk.feature.receive(Data("{\"send\":{\"id\":\"\(id)\",\"token\":\"\(bound.token)\",\"text\":\"ok\",\"returnKey\":false}}".utf8))
        let result = await phone.desk.result(id)
        precondition(result == .init(outcome: .typed, typed: 2, total: 2))
    }
}
