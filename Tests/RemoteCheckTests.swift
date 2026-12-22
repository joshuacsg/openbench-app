import CoreGraphics
import Foundation
import Network

/// The desk alone, with a clock the test can move past its timer.
@MainActor
private final class Bench {
    let surface = FakeSurface()
    let desk: RemoteCheckDesk
    let run = UUID()
    var events: [RemoteCheckEvent] = []
    private let clock: Clock

    final class Clock { var ahead: Duration = .zero }

    init(limits: RemoteCheckDesk.Limits = .init()) {
        let clock = Clock()
        self.clock = clock
        desk = RemoteCheckDesk(readPower: { RemoteCheckPower(onBattery: true, percent: 62, idleSleepMinutes: 10, hasLid: true) },
                               limits: limits, now: { .now.advanced(by: clock.ahead) })
        desk.surface = surface
        desk.attach { [weak self] in self?.events.append($0) }
    }

    func skip(_ time: Duration) { clock.ahead += time }

    func ask(_ request: RemoteCheckRequest) { desk.receive(try! JSONEncoder().encode(request)) }

    func begin(_ id: UUID? = nil) {
        ask(.begin(run: id ?? run, window: desk.window ?? UUID(), displayID: 1))
    }

    /// The newest question, as the phone would quote it.
    var ticket: RemoteCheckTicket {
        for event in events.reversed() {
            switch event {
            case .picture(let ticket, _, _, _, _), .armed(let ticket, _, _, _, _), .result(let ticket, _, _, _): return ticket
            default: continue
            }
        }
        preconditionFailure("no question")
    }

    func answer(_ answer: RemoteCheckAnswer) { ask(.answer(ticket, answer)) }

    var code: String {
        guard case .code(let code) = desk.display else { preconditionFailure("no code shown") }
        return code
    }

    var word: String {
        guard case .word(let word) = desk.display else { preconditionFailure("no word shown") }
        return word
    }

    /// Where a point of the test window is on the streamed display.
    func position(_ point: CGPoint = RemoteCheckLayout.targetCentre) -> RemoteCheckAnswer {
        let place = surface.region!.position(point, in: RemoteCheckLayout.size)!
        return .tap(x: place.x, y: place.y)
    }

    func reachTap() {
        if desk.window == nil { desk.windowOpened() }
        begin()
        answer(.code(code))
        answer(.ready(.tap))
    }

    func reachWord() {
        reachTap()
        answer(position())
        answer(.ready(.word))
    }

    var last: RemoteCheckEvent? { events.last { if case .power = $0 { false } else { true } } }

    /// How a step ended, whatever its ticket.
    var ending: Ending? {
        guard case .result(_, let step, let outcome, let reason)? = last else { return nil }
        return Ending(step, outcome, reason)
    }

    var tapArmed: Bool { if case .armed(_, _, .tap, nil, 1)? = last { desk.display == .target } else { false } }
}

private struct Ending: Equatable {
    let step: RemoteCheckStep
    let outcome: RemoteCheckOutcome
    let reason: RemoteCheckReason?
    init(_ step: RemoteCheckStep, _ outcome: RemoteCheckOutcome, _ reason: RemoteCheckReason?) {
        (self.step, self.outcome, self.reason) = (step, outcome, reason)
    }
}

/// Phone and Mac together. Only what they show is read, as a person would.
@MainActor
private final class Pair {
    static let earlier: RemoteCheckResult = {
        var run = RemoteCheckRun(route: RemoteCheckTests.vpn)
        for step in RemoteCheckStep.allCases { run.end(step, .passed, route: run.route) }
        return RemoteCheckResult(mac: "Test Mac", run: run, date: Date(timeIntervalSince1970: 1_790_000_000))!
    }()

    let bench: Bench
    let link: SlowLink
    let model: RemoteCheckModel
    let store: RemoteCheckStore
    private let suite = "remote-check-pair-\(UUID().uuidString)"

    init(mac: RemoteCheckDesk.Limits = .init(), phone: RemoteCheckModel.Limits = .init()) {
        bench = Bench(limits: mac)
        link = SlowLink(desk: bench.desk)
        store = RemoteCheckStore(defaults: UserDefaults(suiteName: suite)!)
        model = RemoteCheckModel(companion: link, mac: "Test Mac", store: store, limits: phone) {
            .init(connected: true, ready: true, route: RemoteCheckTests.vpn)
        }
        model.displayID = 1
        model.open()
        bench.desk.windowOpened()
        link.flush()
    }

    func finish() { UserDefaults.standard.removePersistentDomain(forName: suite) }

    func start() { model.start(); link.flush() }
    func cancel() { model.cancel(); link.flush() }

    /// The right answer to one step.
    func answer(_ step: RemoteCheckStep) {
        switch step {
        case .picture: model.choose(bench.code)
        case .tap: model.tap(RemoteCheckLayout.targetCentre, in: RemoteCheckLayout.size)
        default: model.type(bench.word)
        }
        link.flush()
    }

    func reach(_ step: RemoteCheckStep) {
        start()
        if step != .picture { answer(.picture) }
        if step == .word { answer(.tap) }
        precondition(model.permits(step), "\(step): \(String(describing: model.run))")
    }

    func pass() {
        reach(.word)
        answer(.word)
        precondition(model.result?.outcome == .passed, "\(String(describing: model.run))")
    }

    func waits(for step: RemoteCheckStep) -> Bool {
        switch (step, bench.desk.display) {
        case (.picture, .code), (.tap, .target), (.word, .word): true
        default: false
        }
    }
}

@main @MainActor
private enum RemoteCheckTests {
    static let vpn = ConnectionRoute(kind: .vpn, underlay: .wifi, address: "100.101.4.9")

    static func main() async throws {
        routes()
        faults()
        steps()
        isolation()
        try await deadlines()
        staleReplies()
        try await neverLongerThanTheMac()
        try await unanswered()
        try await background()
        geometry()
        store()
        power()
        print("Remote check passed (routes, first failed step, Mac decisions, late and repeated packets, history, power)")
    }

    static func routes() {
        func route(_ names: [(String, NWInterface.InterfaceType)], _ address: String?) -> ConnectionRoute {
            ConnectionRoute(interfaces: names.map { .init(name: $0.0, type: $0.1) }, address: address)
        }
        precondition(route([("utun4", .other)], "100.101.4.9").kind == .vpn)
        precondition(route([("utun4", .other), ("en0", .wifi)], "10.0.0.2") == ConnectionRoute(kind: .vpn, underlay: .wifi, address: "10.0.0.2"))
        precondition(route([("ipsec0", .other), ("pdp_ip0", .cellular)], nil).underlay == .cellular)
        precondition(route([("ppp0", .other)], nil).kind == .vpn)
        precondition(route([("en0", .wifi)], "192.168.1.5").kind == .localNetwork)
        precondition(route([("en0", .wifi)], "fe80::1%en0").kind == .localNetwork)
        precondition(route([("en0", .wifi)], "fd12::9").kind == .localNetwork)
        // A CGNAT address proves nothing without a tunnel interface.
        precondition(route([("en0", .wifi)], "100.101.4.9").kind == .unknown)
        precondition(route([("en0", .wifi)], "93.184.216.34").kind == .unknown)
        precondition(route([("en0", .wifi), ("utun4", .other)], "100.101.4.9").kind == .unknown)
        precondition(route([("pdp_ip0", .cellular)], "93.184.216.34") == ConnectionRoute(kind: .cellular, underlay: .cellular, address: "93.184.216.34"))
        precondition(route([("lo0", .loopback)], "127.0.0.1").kind == .loopback)
        precondition(route([], "10.0.0.2").kind == .unknown)
        precondition(ConnectionRoute(kind: .vpn).over(.cellular).underlay == .cellular)
        precondition(ConnectionRoute(kind: .vpn, underlay: .wifi).over(.cellular).underlay == .wifi)
        precondition(ConnectionRoute(kind: .localNetwork).over(.cellular).underlay == .unknown)
        precondition(DeviceUnderlay.preferred(wifi: nil, cellular: true) == .unknown)
        precondition(DeviceUnderlay.preferred(wifi: false, cellular: true) == .cellular)
        precondition(DeviceUnderlay.preferred(wifi: true, cellular: true) == .wifi)
    }

    /// Denied capture, a missed target, a lost route and a stopped companion.
    static func faults() {
        func check(_ expected: RemoteCheckStep, _ repair: RemoteCheckRepair, _ fault: (inout RemoteCheckRun) -> Void) {
            var run = RemoteCheckRun(route: vpn)
            fault(&run)
            precondition(run.failure == expected && run.repair == repair && run.finished && !run.passed, "\(expected) \(run)")
            let stages: [RemoteCheckStep: FailureStage] = [.picture: .picture, .companion: .companion]
            precondition(run.reason?.stage == stages[expected]) // Tap and Word have no shared wording.
            let index = RemoteCheckStep.allCases.firstIndex(of: expected)!
            for (at, step) in RemoteCheckStep.allCases.enumerated() {
                precondition(run.outcome(step) == (at < index ? .passed : at == index ? .failed : .notChecked))
            }
        }
        func pass(_ run: inout RemoteCheckRun, through step: RemoteCheckStep) {
            for next in RemoteCheckStep.allCases.prefix(through: RemoteCheckStep.allCases.firstIndex(of: step)!) {
                run.end(next, .passed, route: vpn)
            }
        }
        check(.picture, .screenRecording) { run in
            pass(&run, through: .companion)
            run.end(.picture, .failed, reason: .noVideo, route: vpn)
        }
        check(.tap, .tapTarget) { run in
            pass(&run, through: .picture)
            run.end(.tap, .failed, reason: .missedTarget, route: vpn)
        }
        check(.word, .vpn) { run in
            pass(&run, through: .tap)
            run.end(.word, .passed, route: ConnectionRoute(kind: .cellular, underlay: .cellular))
        }
        check(.companion, .port) { run in
            pass(&run, through: .connection)
            run.end(.companion, .failed, reason: .companionUnavailable, route: vpn)
        }
        // No step can pass on another route, and only the current one can end.
        for (index, step) in RemoteCheckStep.allCases.enumerated() {
            var run = RemoteCheckRun(route: vpn)
            if index > 0 { pass(&run, through: RemoteCheckStep.allCases[index - 1]) }
            for other in RemoteCheckStep.allCases where other != step { run.end(other, .passed, route: vpn) }
            precondition(run.current == step)
            run.end(step, .passed, route: ConnectionRoute(kind: .vpn, underlay: .cellular, address: vpn.address))
            precondition(run.outcome(step) == .failed && !run.passed && run.reason == .routeChanged)
            run.end(step, .passed, route: vpn)
            precondition(!run.passed)
        }
    }

    static func steps() {
        let shut = Bench()
        shut.begin()
        precondition(shut.events == [.closed] && shut.desk.display == .waiting)

        let bench = Bench()
        bench.desk.windowOpened()
        guard let window = bench.desk.window else { preconditionFailure() }
        precondition(bench.events == [.opened(window: window)])
        bench.begin()
        guard case .picture(_, 120_000, let options, 1, let region?)? = bench.last else { preconditionFailure("\(bench.events)") }
        precondition(Set(options).count == 6 && options.contains(bench.code) && options.allSatisfy { $0.count == 4 } && region.valid)
        // Steps can't be skipped, not even with the right ticket.
        for early in [RemoteCheckAnswer.ready(.tap), .ready(.word), bench.position(), .word("river")] { bench.answer(early) }
        let first = bench.code
        bench.answer(.code(options.first { $0 != first }))
        guard case .picture(_, _, let again, 2, _)? = bench.last else { preconditionFailure() }
        precondition(bench.code != first && again.contains(bench.code) && !again.contains(first))
        bench.answer(.code(bench.code))
        precondition(bench.ending == Ending(.picture, .passed, nil))
        bench.answer(.ready(.word)) // Cannot skip the tap.
        precondition(bench.ending == Ending(.picture, .passed, nil))
        bench.answer(.ready(.tap))
        precondition(bench.tapArmed)
        bench.answer(bench.position(CGPoint(x: 20, y: 20))) // Missed. Not a pass.
        precondition(bench.tapArmed)
        // The corner of the square around the target is not on it.
        let corner = RemoteCheckLayout.targetCentre.x + RemoteCheckLayout.targetRadius - 2
        bench.answer(bench.position(CGPoint(x: corner, y: corner - 34)))
        precondition(bench.tapArmed)
        bench.answer(bench.position())
        precondition(bench.ending == Ending(.tap, .passed, nil))
        bench.answer(.ready(.word))
        let word = bench.word
        guard case .armed(_, 60_000, .word, word, 1)? = bench.last else { preconditionFailure("\(bench.events)") }
        bench.answer(.word("wrong"))
        guard case .armed(_, _, .word, word, 2)? = bench.last else { preconditionFailure() }
        bench.answer(.word(word.uppercased()))
        precondition(bench.ending == Ending(.word, .passed, nil) && bench.desk.display == .done(passed: true))

        func fresh(_ change: (Bench) -> Void) -> Bench { let bench = Bench(); change(bench); return bench }
        // Nothing seen, and two wrong codes or words.
        let blind = fresh { $0.desk.windowOpened(); $0.begin(); $0.answer(.code(nil)) }
        precondition(blind.ending == Ending(.picture, .failed, .codeNotSeen))
        let wrong = fresh { $0.desk.windowOpened(); $0.begin(); $0.answer(.code("0")); $0.answer(.code("0")) }
        precondition(wrong.ending == Ending(.picture, .failed, .wrongCode))
        let typo = fresh { $0.reachWord(); $0.answer(.word("zzz")); $0.answer(.word("zzz")) }
        precondition(typo.ending == Ending(.word, .failed, .wrongWord))
        let covered = fresh { $0.surface.targetExposed = false; $0.reachTap() }
        precondition(covered.ending == Ending(.tap, .notChecked, .covered))
        let elsewhere = fresh { $0.surface.region = nil; $0.reachTap() }
        precondition(elsewhere.ending == Ending(.tap, .notChecked, .covered))
        // A picture drawn at the wrong scale puts the target somewhere else.
        let scaled = fresh { bench in
            bench.reachTap()
            guard case .tap(let x, let y) = bench.position() else { return }
            bench.answer(.tap(x: x * 1.2, y: y * 1.2))
        }
        precondition(scaled.tapArmed)
        // Dragging the window moves the target with it.
        let dragged = fresh { bench in
            bench.reachTap()
            let old = bench.position()
            bench.surface.region = RemoteCheckRegion(window: CGRect(x: 20, y: 40, width: 420, height: 320),
                                                     display: CGRect(x: 0, y: 0, width: 1512, height: 982))
            bench.answer(old)
            precondition(bench.tapArmed)
            bench.answer(bench.position())
        }
        precondition(dragged.ending == Ending(.tap, .passed, nil))
    }

    /// Every packet that must not count. Each one is the packet that would have
    /// passed the step a moment earlier.
    static func isolation() {
        /// Sends the right answer to Tap or Word after `change` and expects silence.
        func dropped(_ step: RemoteCheckStep, _ name: String, line: UInt = #line, _ change: (Bench) -> Void) {
            let bench = Bench()
            step == .tap ? bench.reachTap() : bench.reachWord()
            let ticket = bench.ticket
            let answer = step == .tap ? bench.position() : .word(bench.word)
            change(bench)
            let (count, display) = (bench.events.count, bench.desk.display)
            bench.ask(.answer(ticket, answer))
            let passes = bench.events.dropFirst(count).filter { if case .result(_, _, .passed, _) = $0 { true } else { false } }
            precondition(passes.isEmpty && bench.desk.display == display, "\(name): \(bench.events.suffix(2))", line: line)
        }
        for step in [RemoteCheckStep.tap, .word] {
            // Done and Stream stopping both close the window.
            dropped(step, "closed window") { $0.desk.windowClosed() }
            dropped(step, "reopened window") { $0.desk.windowClosed(); $0.desk.windowOpened() }
            dropped(step, "reopened window with a new run") { bench in
                bench.desk.windowClosed()
                bench.desk.windowOpened()
                bench.begin(UUID())
                bench.answer(.code(bench.code))
                bench.answer(.ready(.tap))
            }
            dropped(step, "new run in the same window") { $0.begin(UUID()) }
            dropped(step, "cancelled run") { $0.ask(.cancel(run: $0.run)) }
            dropped(step, "lost link") { $0.desk.detached() }
            dropped(step, "another attachment") { bench in
                bench.desk.detached()
                bench.desk.attach { bench.events.append($0) }
            }
        }

        // Past the limit, before the Mac's own timer had its turn.
        let late = Bench()
        late.reachTap()
        late.skip(.seconds(20))
        late.answer(late.position())
        precondition(late.ending == Ending(.tap, .notChecked, .noAnswer), "\(String(describing: late.last))")
        let slow = Bench()
        slow.reachWord()
        slow.skip(.seconds(60))
        slow.answer(.word(slow.word))
        precondition(slow.ending == Ending(.word, .notChecked, .noAnswer))
        // A miss doesn't restart the clock.
        let missed = Bench()
        missed.reachTap()
        missed.skip(.seconds(15))
        missed.answer(missed.position(CGPoint(x: 5, y: 5)))
        guard case .armed(_, let left, .tap, _, _)? = missed.last, (1...5_000).contains(left) else {
            preconditionFailure("\(String(describing: missed.last))")
        }
        missed.skip(.seconds(5))
        missed.answer(missed.position())
        precondition(missed.ending == Ending(.tap, .failed, .missedTarget))

        // Repeats: a second copy finds no open question.
        let twice = Bench()
        twice.reachTap()
        let (tap, position) = (twice.ticket, twice.position())
        for _ in 0..<3 { twice.ask(.answer(tap, position)) }
        twice.answer(.ready(.word))
        let (word, text) = (twice.ticket, twice.word)
        twice.ask(.answer(tap, position))
        twice.ask(.answer(word, .word("nope")))
        twice.ask(.answer(word, .word(text))) // Right, but for the first attempt.
        guard case .armed(_, _, .word, text, 2)? = twice.last else { preconditionFailure("\(String(describing: twice.last))") }
        twice.begin() // The same run can't start over.
        precondition(twice.word == text)

        // A packet for the window that was open before.
        let stale = Bench()
        stale.desk.windowOpened()
        let old = stale.desk.window!
        stale.desk.windowClosed()
        stale.desk.windowOpened()
        stale.ask(.begin(run: stale.run, window: old, displayID: 1))
        precondition(stale.desk.display == .waiting && stale.desk.window != old)

        // Someone else's packets, right in everything but the run.
        let first = Bench()
        first.reachTap()
        let count = first.events.count
        let foreign = RemoteCheckTicket(run: UUID(), number: first.ticket.number)
        first.ask(.answer(foreign, first.position()))
        first.ask(.answer(foreign, first.position(CGPoint(x: 5, y: 5))))
        first.ask(.cancel(run: foreign.run))
        precondition(first.events.count == count && first.tapArmed)
        first.answer(first.position())
        precondition(first.ending == Ending(.tap, .passed, nil))

        // Another app comes to the front or covers the window during Word.
        // Nothing is typed there, so it makes no difference.
        let covered = Bench()
        covered.reachWord()
        covered.surface.targetExposed = false
        covered.surface.region = nil
        covered.answer(.word(covered.word))
        precondition(covered.ending == Ending(.word, .passed, nil))
    }

    static func deadlines() async throws {
        let brief = Duration.milliseconds(30)
        let limits = RemoteCheckDesk.Limits(picture: brief, handoff: brief, tap: brief, word: brief)
        func after(_ change: (Bench) -> Void) async throws -> Ending? {
            let bench = Bench(limits: limits)
            bench.desk.windowOpened()
            change(bench)
            let answered = bench.ticket
            try await Task.sleep(for: .milliseconds(200))
            let ending = bench.ending
            bench.ask(.answer(answered, .code(bench.events.isEmpty ? nil : "0")))
            precondition(bench.ending == ending)
            return ending
        }
        let picture = try await after { $0.begin() }
        precondition(picture == Ending(.picture, .notChecked, .noAnswer))
        let quiet = try await after { $0.begin(); $0.answer(.code($0.code)) }
        precondition(quiet == Ending(.tap, .notChecked, .noAnswer))
        let nothing = try await after { $0.reachTap() }
        precondition(nothing == Ending(.tap, .notChecked, .noAnswer))
        let missed = try await after { $0.reachTap(); $0.answer($0.position(CGPoint(x: 1, y: 1))) }
        precondition(missed == Ending(.tap, .failed, .missedTarget))
        let silent = try await after { $0.reachWord() }
        precondition(silent == Ending(.word, .notChecked, .noAnswer))
    }

    /// Replies that were on their way when the person stopped the check.
    static func staleReplies() {
        let pair = Pair()
        defer { pair.finish() }
        pair.pass()
        precondition(pair.model.rows.first { $0.id == "vpn.wifi" }?.result?.outcome == .passed)
        for step in [RemoteCheckStep.picture, .tap, .word] {
            pair.reach(step)
            pair.link.holdsReplies = true
            pair.answer(step)
            pair.cancel()
            precondition(pair.model.run == nil)
            pair.start()
            pair.link.holdsReplies = false
            pair.link.flush()
            // The old answer was right, and still says nothing about this run.
            precondition(pair.model.run?.current == .picture && pair.model.run?.outcome(.picture) == nil, "\(step)")
            guard case .code(let options, 1) = pair.model.prompt, options.contains(pair.bench.code) else {
                preconditionFailure("\(step): \(pair.model.prompt)")
            }
            pair.cancel()
            precondition(pair.bench.desk.display == .waiting)
        }
        // An answer and a cancel that both arrive after the next run has begun
        // are sent for the old one. The link keeps their order.
        pair.reach(.tap)
        pair.link.holdsRequests = true
        pair.answer(.tap)
        pair.cancel()
        pair.start()
        pair.link.holdsRequests = false
        pair.link.flush()
        precondition(pair.model.run?.current == .picture && pair.waits(for: .picture))
        for step in [RemoteCheckStep.picture, .tap, .word] { pair.answer(step) }
        precondition(pair.model.result?.outcome == .passed && pair.store.results.count == 1)
    }

    /// With the question held back for part of the Mac's limit, the phone still
    /// gives up first. Checked every few milliseconds on the actor both share.
    static func neverLongerThanTheMac() async throws {
        let limit = Duration.milliseconds(240)
        for step in [RemoteCheckStep.picture, .tap, .word] {
            for held in [0, 90, 400] {
                let pair = Pair(mac: .init(picture: limit, handoff: .seconds(5), tap: limit, word: limit))
                defer { pair.finish() }
                pair.link.holdsQuestion = step
                pair.start()
                if step != .picture { pair.answer(.picture) }
                if step == .word { pair.answer(.tap) }
                precondition(pair.waits(for: step) && !pair.model.permits(step))
                try await Task.sleep(for: .milliseconds(held))
                pair.link.holdsQuestion = nil
                pair.link.flush()
                var armed = 0
                for _ in 0..<150 {
                    if pair.model.permits(step) {
                        armed += 1
                        precondition(pair.waits(for: step), "\(step) still armed after the Mac gave up, held \(held)")
                    }
                    pair.link.flush()
                    try await Task.sleep(for: .milliseconds(2))
                }
                precondition(held == 400 ? armed == 0 : armed > 0, "\(step) held \(held): \(armed)")
                precondition(pair.model.run?.reason == .noAnswer && pair.model.run?.outcome(step) == .notChecked, "\(step) \(held)")
            }
        }
    }

    /// Nobody answers. The phone hears that from the Mac and keeps the last result.
    static func unanswered() async throws {
        let good = Pair.earlier
        let pair = Pair(mac: .init(picture: .milliseconds(40)))
        defer { pair.finish() }
        pair.store.save(good)
        pair.start()
        precondition(pair.waits(for: .picture))
        try await Task.sleep(for: .milliseconds(200))
        precondition(pair.model.prompt == .waiting && !pair.model.permits(.picture), "codes still offered")
        pair.link.flush()
        precondition(pair.model.run?.outcome(.picture) == .notChecked && pair.model.run?.reason == .noAnswer &&
                     pair.model.run?.repair == .answer, "\(String(describing: pair.model.run))")
        precondition(pair.model.result != nil && pair.store.results == [good], "an unanswered check replaced a result")
        // Closing the window says nothing about the route either.
        pair.start()
        pair.bench.desk.windowClosed()
        pair.link.flush()
        precondition(pair.model.run?.reason == .windowClosed && pair.store.results == [good])
        // A Mac that goes quiet does.
        let mute = Pair(phone: .init(picture: .milliseconds(30), reply: .milliseconds(30)))
        defer { mute.finish() }
        mute.link.holdsReplies = true
        mute.start()
        try await Task.sleep(for: .milliseconds(150))
        precondition(mute.model.run?.reason == .companionUnavailable && mute.store.results.count == 1)
    }

    /// The viewer closes the link itself in the background, while the video still
    /// counts as connected.
    static func background() async throws {
        for step in [RemoteCheckStep.picture, .tap, .word] {
            let pair = Pair()
            defer { pair.finish() }
            pair.store.save(Pair.earlier)
            pair.reach(step)
            pair.link.drop(byViewer: true)
            precondition(!pair.model.permits(step))
            try await Task.sleep(for: .milliseconds(20))
            precondition(pair.model.run == nil && pair.model.result == nil && pair.store.results == [Pair.earlier], "\(step)")
            // A link that breaks is still a failure.
            pair.link.connect()
            pair.link.flush()
            pair.reach(step)
            pair.link.drop(byViewer: false)
            precondition(!pair.model.permits(step))
            try await Task.sleep(for: .milliseconds(20))
            precondition(pair.model.run?.reason == .companionUnavailable && pair.store.results.map(\.outcome) == [.failed])
        }
    }

    static func geometry() {
        let content = CGRect(x: 100, y: 200, width: 420, height: 320)
        precondition(RemoteCheckLayout.flip(content, primaryHeight: 982) == CGRect(x: 100, y: 462, width: 420, height: 320))
        let region = RemoteCheckRegion(window: CGRect(x: 756, y: 0, width: 420, height: 320), display: CGRect(x: 756, y: 0, width: 1512, height: 982))!
        let place = region.position(CGPoint(x: 105, y: 80), in: CGSize(width: 210, height: 160))!
        precondition(abs(place.x * 1512 - 210) < 0.001 && abs(place.y * 982 - 160) < 0.001, "\(place)")
        let back = region.content(place)
        precondition(abs(back.x - 210) < 0.001 && abs(back.y - 160) < 0.001)
        precondition(region.position(CGPoint(x: 211, y: 0), in: CGSize(width: 210, height: 160)) == nil)
        precondition(RemoteCheckRegion(window: CGRect(x: -5, y: 0, width: 10, height: 10), display: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
        precondition(RemoteCheckLayout.hits(CGPoint(x: 210 + 45, y: 176)) && !RemoteCheckLayout.hits(CGPoint(x: 210 + 47, y: 176)))
    }

    static func store() {
        let name = "remote-check-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let store = RemoteCheckStore(defaults: defaults)
        func result(_ mac: String, _ route: ConnectionRoute, _ date: Date, failing: RemoteCheckReason? = nil) -> RemoteCheckResult {
            var run = RemoteCheckRun(route: route)
            for step in RemoteCheckStep.allCases {
                if step == .tap, let failing { run.end(step, .failed, reason: failing, route: route) }
                run.end(step, .passed, route: route)
            }
            return RemoteCheckResult(mac: mac, run: run, date: date)!
        }
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let kinds: [ConnectionRoute.Kind] = [.loopback, .localNetwork, .unknown]
        var filled = 0
        for index in 0..<200 {
            let route = ConnectionRoute(kind: kinds[index % 3], underlay: ConnectionRoute.Underlay.allCases[index % 2],
                                        address: index.isMultiple(of: 2) ? "100.64.0.\(index % 250)" : "10.0.0.\(index % 250)")
            let passed = result("Test Mac", route, start.addingTimeInterval(Double(index)))
            precondition(passed.outcome == .passed)
            store.save(passed)
            filled += store.rows(mac: "Test Mac").filter { [.vpn, .cellular].contains($0.kind) && $0.result != nil }.count
        }
        precondition(filled == 0, "\(filled) passes in a VPN or cellular row")
        precondition(store.results.count == RemoteCheckStore.limit)
        store.save(result("Test Mac", vpn, start, failing: .missedTarget))
        var rows = store.rows(mac: "Test Mac")
        precondition(rows.first { $0.id == "vpn.wifi" }?.result?.outcome == .failed && rows.first { $0.id == "vpn.cellular" }?.result == nil)
        store.save(result("Test Mac", vpn, start.addingTimeInterval(500)))
        rows = RemoteCheckStore(defaults: defaults).rows(mac: "Test Mac") // As after a relaunch.
        precondition(rows.first { $0.id == "vpn.wifi" }?.result?.outcome == .passed)
        precondition(Set(rows.map(\.id)).count == rows.count)
        precondition(store.rows(mac: "Other Mac").map(\.id) == ["localNetwork.wifi", "vpn.wifi", "vpn.cellular"] &&
                     store.rows(mac: "Other Mac").allSatisfy { $0.result == nil })
        // Unfinished checks have no result to save.
        var half = RemoteCheckRun(route: vpn)
        half.end(.connection, .passed, route: vpn)
        precondition(RemoteCheckResult(mac: "Test Mac", run: half) == nil)
        // Results from the design that clicked and typed are never shown.
        let earlier = "remote-check-\(UUID().uuidString)"
        let previous = UserDefaults(suiteName: earlier)!
        defer { previous.removePersistentDomain(forName: earlier) }
        previous.set(try! JSONEncoder().encode([result("Test Mac", vpn, start)]), forKey: "remoteCheck.v1")
        precondition(RemoteCheckStore(defaults: previous).rows(mac: "Test Mac").allSatisfy { $0.result == nil })
        let old = result("Test Mac", vpn, start)
        precondition(!old.isStale(at: start.addingTimeInterval(86_399)) && old.isStale(at: start.addingTimeInterval(86_400)))
    }

    static func power() {
        let text = """
        Battery Power:
         Sleep On Power Button 1
         displaysleep         2
         sleep                10
         disksleep            10
        AC Power:
         displaysleep         10
         sleep                0
        """
        precondition(PowerStatus.idleSleep(in: text, onBattery: true) == 10)
        precondition(PowerStatus.idleSleep(in: text, onBattery: false) == 0)
        precondition(PowerStatus.idleSleep(in: "AC Power:\n sleep x\n", onBattery: false) == nil)
        precondition(PowerStatus.idleSleep(in: "AC Power:\n sleep 5\n", onBattery: true) == nil)
        precondition(PowerStatus.idleSleep(in: "", onBattery: true) == nil)
    }
}
