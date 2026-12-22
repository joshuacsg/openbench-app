import CoreGraphics
import Foundation
import Network

@MainActor
private final class FakeFilter: EngineInputFiltering {
    var allowed = true
    var isRunning = false
    var starts = 0
    var finishes = 0
    private var gate = EngineInputGate(engine: 0)
    private var report: ((EngineInput) -> Void)?
    private(set) var forwarded: [EngineEvent] = []

    func start(engine: pid_t, onInput: @escaping (EngineInput) -> Void) -> Bool {
        guard allowed else { return false }
        starts += 1
        gate = EngineInputGate(engine: engine)
        report = onInput
        isRunning = true
        return true
    }

    func finish() { report = nil; isRunning = false; finishes += 1 }

    /// Same path as the real callback.
    func deliver(_ event: EngineEvent) {
        guard isRunning else { forwarded.append(event); return }
        let decision = gate.decide(event)
        if !decision.consume { forwarded.append(event) }
        if let input = decision.input { report?(input) }
    }

    func disable() {
        let current = report
        finish()
        current?(.disabled)
    }
}

@MainActor
private final class FakeSurface: RemoteCheckSurface {
    var region: RemoteCheckRegion? = RemoteCheckRegion(window: CGRect(x: 500, y: 300, width: 420, height: 320),
                                                       display: CGRect(x: 0, y: 0, width: 1512, height: 982))
    var targetExposed = true
    let target = RemoteCheckLayout.target(content: CGRect(x: 500, y: 300, width: 420, height: 320))
    func place(on displayID: UInt32) -> RemoteCheckRegion? { displayID == 1 ? region : nil }
}

/// The desk, a phone's run and fake input, without a network.
@MainActor
private final class Bench {
    let engine: pid_t = 4242
    let filter = FakeFilter()
    let surface = FakeSurface()
    var pid: pid_t? = 4242
    var secure = false
    var events: [RemoteCheckEvent] = []
    let desk: RemoteCheckDesk

    init(limits: RemoteCheckDesk.Limits = .init()) {
        weak var owner: Bench?
        desk = RemoteCheckDesk(filter: filter, enginePID: { owner?.pid }, secureInput: { owner?.secure ?? false },
                               readPower: { RemoteCheckPower(onBattery: true, percent: 62, idleSleepMinutes: 10, hasLid: true) },
                               limits: limits)
        owner = self
        desk.surface = surface
        desk.attach { [weak self] in self?.events.append($0) }
    }

    func ask(_ request: RemoteCheckRequest) { desk.receive(try! JSONEncoder().encode(request)) }

    var code: String {
        guard case .code(let code) = desk.display else { preconditionFailure("no code shown") }
        return code
    }

    var word: String {
        guard case .word(let word) = desk.display else { preconditionFailure("no word shown") }
        return word
    }

    func reachTap() {
        desk.windowOpened()
        ask(.begin(displayID: 1))
        ask(.choose(code: code))
        ask(.arm(step: .tap))
    }

    func click(_ point: CGPoint? = nil, pid: Int64? = nil) {
        let point = point ?? CGPoint(x: surface.target.midX, y: surface.target.midY)
        for kind in [EngineEvent.Kind.press(button: 0), .release(button: 0)] {
            filter.deliver(EngineEvent(kind: kind, sourcePID: pid ?? Int64(engine), location: point))
        }
    }

    func type(_ text: String, pid: Int64? = nil) {
        filter.deliver(EngineEvent(kind: .keyDown(code: 0, text: text), sourcePID: pid ?? Int64(engine)))
    }

    var last: RemoteCheckEvent? { events.last { if case .power = $0 { false } else { true } } }
}

@main @MainActor
private enum RemoteCheckTests {
    static let vpn = ConnectionRoute(kind: .vpn, underlay: .wifi, address: "100.101.4.9")

    static func main() async throws {
        routes()
        faults()
        steps()
        try await deadlines()
        filterConsumption()
        cgEvents()
        store()
        power()
        print("Remote check passed (routes, first failed step, Mac decisions, filter, history, power)")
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

    /// Denied capture, denied input, a lost route and a stopped companion.
    static func faults() {
        func check(_ expected: RemoteCheckStep, _ repair: RemoteCheckRepair, _ fault: (inout RemoteCheckRun) -> Void) {
            var run = RemoteCheckRun(route: vpn)
            fault(&run)
            precondition(run.failure == expected && run.repair == repair && run.finished && !run.passed, "\(expected) \(run)")
            let stages: [RemoteCheckStep: FailureStage] = [.picture: .picture, .tap: .input, .companion: .companion]
            precondition(run.reason?.stage == stages[expected]) // A changed route has no shared wording.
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
        // The desk itself reports the denied input.
        let bench = Bench()
        bench.filter.allowed = false
        bench.reachTap()
        guard case .result(.tap, .failed, let reason)? = bench.last else { preconditionFailure("\(bench.events)") }
        check(.tap, .accessibility) { run in
            pass(&run, through: .picture)
            run.end(.tap, .failed, reason: reason, route: vpn)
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
        let closed = Bench()
        closed.ask(.begin(displayID: 1))
        precondition(closed.events == [.closed] && closed.desk.display == .waiting)

        let bench = Bench()
        bench.desk.windowOpened()
        bench.ask(.arm(step: .tap)) // Out of order.
        bench.ask(.arm(step: .word))
        precondition(bench.events == [.opened] && bench.filter.starts == 0)
        bench.ask(.begin(displayID: 1))
        guard case .picture(let options, 1, let region?)? = bench.last else { preconditionFailure() }
        precondition(Set(options).count == 6 && options.contains(bench.code) && options.allSatisfy { $0.count == 4 } && region.valid)
        let first = bench.code
        bench.ask(.choose(code: options.first { $0 != first }))
        guard case .picture(let again, 2, _)? = bench.last else { preconditionFailure() }
        precondition(bench.code != first && again.contains(bench.code) && !again.contains(first))
        bench.ask(.choose(code: bench.code))
        precondition(bench.last == .result(step: .picture, outcome: .passed, reason: nil))
        bench.ask(.arm(step: .word)) // Cannot skip the tap.
        precondition(bench.filter.starts == 0)
        bench.ask(.arm(step: .tap))
        precondition(bench.last == .armed(step: .tap, word: nil, attempt: 1))
        bench.click(CGPoint(x: 20, y: 20)) // Missed, consumed, not a pass.
        precondition(bench.last == .armed(step: .tap, word: nil, attempt: 1) && bench.filter.forwarded.isEmpty)
        bench.click()
        precondition(bench.last == .result(step: .tap, outcome: .passed, reason: nil) && bench.filter.isRunning)
        bench.ask(.arm(step: .word))
        let word = bench.word
        precondition(bench.last == .armed(step: .word, word: word, attempt: 1))
        bench.type("wrong")
        bench.type("x")
        precondition(bench.word == word)
        for _ in 0..<8 { bench.filter.deliver(EngineEvent(kind: .keyDown(code: 51, text: "\u{8}"), sourcePID: 4242)) }
        for letter in word { bench.type(String(letter)) }
        precondition(bench.last == .result(step: .word, outcome: .passed, reason: nil), "\(bench.events.suffix(3))")
        precondition(bench.desk.display == .done(passed: true) && bench.filter.forwarded.isEmpty)

        func fresh(_ change: (Bench) -> Void) -> Bench { let bench = Bench(); change(bench); return bench }
        // Nothing seen, and two wrong codes.
        let blind = fresh { $0.desk.windowOpened(); $0.ask(.begin(displayID: 1)); $0.ask(.choose(code: nil)) }
        precondition(blind.last == .result(step: .picture, outcome: .failed, reason: .codeNotSeen))
        let wrong = fresh { $0.desk.windowOpened(); $0.ask(.begin(displayID: 1)); $0.ask(.choose(code: "0")); $0.ask(.choose(code: "0")) }
        precondition(wrong.last == .result(step: .picture, outcome: .failed, reason: .wrongCode))
        // Without a process ID nothing may pass, and the word is never requested.
        let missing = fresh { $0.reachTap(); $0.click(pid: 0); $0.ask(.arm(step: .word)) }
        precondition(missing.last == .result(step: .tap, outcome: .notChecked, reason: .unattributed))
        precondition(missing.filter.finishes > 0 && !missing.filter.isRunning)
        let other = fresh { $0.reachTap(); $0.click(pid: 77) }
        precondition(other.last == .armed(step: .tap, word: nil, attempt: 1) && other.filter.forwarded.count == 2)
        let stopped = fresh { $0.pid = nil; $0.reachTap() }
        precondition(stopped.last == .result(step: .tap, outcome: .notChecked, reason: .engineMissing) && stopped.filter.starts == 0)
        let covered = fresh { $0.surface.targetExposed = false; $0.reachTap() }
        precondition(covered.last == .result(step: .tap, outcome: .notChecked, reason: .covered))
        let elsewhere = fresh { $0.surface.region = nil; $0.reachTap() }
        precondition(elsewhere.last == .result(step: .tap, outcome: .notChecked, reason: .covered))
        // macOS switches the filter off during each step, and between them.
        let tapOff = fresh { $0.reachTap(); $0.filter.disable(); $0.click() }
        precondition(tapOff.last == .result(step: .tap, outcome: .notChecked, reason: .filterDisabled))
        let between = fresh { $0.reachTap(); $0.click(); $0.filter.disable(); $0.ask(.arm(step: .word)) }
        precondition(between.last == .result(step: .word, outcome: .notChecked, reason: .filterDisabled))
        let silent = fresh { $0.reachTap(); $0.click(); $0.filter.isRunning = false; $0.ask(.arm(step: .word)) }
        precondition(silent.last == .result(step: .word, outcome: .notChecked, reason: .filterDisabled))
        let wordOff = fresh { $0.reachTap(); $0.click(); $0.ask(.arm(step: .word)); $0.filter.disable() }
        precondition(wordOff.last == .result(step: .word, outcome: .notChecked, reason: .filterDisabled))
        let password = fresh { $0.reachTap(); $0.click(); $0.secure = true; $0.ask(.arm(step: .word)) }
        precondition(password.last == .result(step: .word, outcome: .notChecked, reason: .secureInput))
        let typo = fresh { $0.reachTap(); $0.click(); $0.ask(.arm(step: .word)); $0.type("zzzzzz") }
        guard case .armed(.word, _, 2)? = typo.last else { preconditionFailure() }
        typo.type("zzzzzz")
        precondition(typo.last == .result(step: .word, outcome: .failed, reason: .wrongWord))
        // Closing the window or losing the phone ends the filter.
        let gone = fresh { $0.reachTap(); $0.desk.windowClosed() }
        precondition(gone.last == .closed && !gone.filter.isRunning)
        let lost = fresh { $0.reachTap(); $0.desk.detached(); $0.click() }
        precondition(lost.last == .armed(step: .tap, word: nil, attempt: 1) && !lost.filter.isRunning && lost.desk.display == .waiting)
    }

    static func deadlines() async throws {
        let limits = RemoteCheckDesk.Limits(tap: .milliseconds(30), word: .milliseconds(30), idle: .seconds(5))
        func after(_ change: (Bench) -> Void) async throws -> RemoteCheckEvent? {
            let bench = Bench(limits: limits)
            bench.reachTap()
            change(bench)
            try await Task.sleep(for: .milliseconds(250))
            precondition(!bench.filter.isRunning)
            return bench.last
        }
        let nothing = try await after { _ in }
        precondition(nothing == .result(step: .tap, outcome: .failed, reason: .nothingArrived))
        let missed = try await after { $0.click(CGPoint(x: 1, y: 1)) }
        precondition(missed == .result(step: .tap, outcome: .failed, reason: .missedTarget))
        let quiet = try await after { $0.click(); $0.ask(.arm(step: .word)) }
        precondition(quiet == .result(step: .word, outcome: .failed, reason: .noWord))
    }

    /// 50 clicks and 50 words, half of each from the engine.
    static func filterConsumption() {
        var gate = EngineInputGate(engine: 4242)
        var consumed = [String: Int](), forwarded = [String: Int]()
        for index in 0..<50 {
            let pid: Int64 = index.isMultiple(of: 2) ? 4242 : Int64(500 + index)
            let owner = pid == 4242 ? "engine" : "other"
            let kinds: [EngineEvent.Kind] = [.press(button: Int64(index % 3)), .drag, .release(button: Int64(index % 3)), .scroll,
                                             .keyDown(code: 0, text: "river"), .keyUp(code: 0)]
            for kind in kinds {
                let result = gate.decide(EngineEvent(kind: kind, sourcePID: pid))
                if result.consume { consumed[owner, default: 0] += 1 } else { forwarded[owner, default: 0] += 1 }
                if owner == "other" { precondition(result.input == nil) }
            }
        }
        precondition(consumed == ["engine": 150] && forwarded == ["other": 150], "\(consumed) \(forwarded)")
        precondition(!gate.pendingReleases)
        // Repeated releases stay consumed. One pressed before the filter passes.
        precondition(gate.decide(EngineEvent(kind: .release(button: 1), sourcePID: 4242)).consume)
        precondition(!gate.decide(EngineEvent(kind: .release(button: 7), sourcePID: 4242)).consume)
        _ = gate.decide(EngineEvent(kind: .press(button: 0), sourcePID: 4242))
        precondition(gate.pendingReleases)
        // An unknown engine matches nothing, not even events without an ID.
        var none = EngineInputGate(engine: 0)
        precondition(!none.decide(EngineEvent(kind: .press(button: 0), sourcePID: 0)).consume)
        precondition(gate.decide(EngineEvent(kind: .press(button: 0), sourcePID: 0)).input == .unattributedPress(.zero))
    }

    /// Real event objects, never posted.
    static func cgEvents() {
        let point = CGPoint(x: 710, y: 476)
        let press = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
        press.setIntegerValueField(.eventSourceUnixProcessID, value: 4242)
        let reduced = EngineEvent(.leftMouseDown, press)!
        precondition(reduced.kind == .press(button: 0) && reduced.sourcePID == 4242 && reduced.location == point)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        key.keyboardSetUnicodeString(stringLength: 5, unicodeString: Array("river".utf16))
        precondition(EngineEvent(.keyDown, key)!.kind == .keyDown(code: 0, text: "river"))
        let back = CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: true)!
        var gate = EngineInputGate(engine: 4242)
        var event = EngineEvent(.keyDown, back)!
        event.sourcePID = 4242
        precondition(gate.decide(event).input == .deleteBackward)
        precondition(EngineEvent(.mouseMoved, press) == nil)

        let content = CGRect(x: 100, y: 200, width: 420, height: 320)
        precondition(RemoteCheckLayout.flip(content, primaryHeight: 982) == CGRect(x: 100, y: 462, width: 420, height: 320))
        let region = RemoteCheckRegion(window: CGRect(x: 756, y: 0, width: 420, height: 320), display: CGRect(x: 756, y: 0, width: 1512, height: 982))!
        let pixel = region.pixel(CGPoint(x: 105, y: 80), in: CGSize(width: 210, height: 160), canvas: CGSize(width: 1512, height: 982))!
        precondition(pixel == (210, 160), "\(pixel)")
        precondition(region.pixel(CGPoint(x: 211, y: 0), in: CGSize(width: 210, height: 160), canvas: CGSize(width: 9, height: 9)) == nil)
        precondition(RemoteCheckRegion(window: CGRect(x: -5, y: 0, width: 10, height: 10), display: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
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
        store.save(result("Test Mac", vpn, start, failing: .nothingArrived))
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
