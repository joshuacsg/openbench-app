// No real cover is ever shown. The controller runs against fake screens. The two
// process checks use a 24-point window that never takes focus.
import AppKit

@MainActor
private final class FakeScreens: ScreenCoverSystem {
    static let temporary = CoverScreen(id: 71, frame: CGRect(x: 0, y: 900, width: 1280, height: 800))
    static let own = CoverScreen(id: 60, frame: CGRect(x: 4000, y: 0, width: 1920, height: 1080))
    static let panel = CoverScreen(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
    static let monitor = CoverScreen(id: 2, frame: CGRect(x: 1440, y: 0, width: 2560, height: 1440))
    static let third = CoverScreen(id: 3, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080))

    var screens = [panel, monitor, temporary, own]
    var mirrored: Set<UInt32> = []
    var canWatchKeys = true
    var keysArrive = true
    var watchable = true
    var failsOn: UInt32?
    var covers: [UInt32] = []
    var log: [String] = []
    var explained: Bool?
    var input: ((Int64?) -> Void)?
    var interrupted: ((ScreenCoverReason) -> Void)?
    var tick: (@MainActor () -> Void)?
    var watching: Bool { input != nil }

    func isMirrored(_ display: UInt32) -> Bool { mirrored.contains(display) }
    func watch(engine: Int32?, input: @escaping (Int64?) -> Void,
               interrupted: @escaping (ScreenCoverReason) -> Void, tick: @escaping @MainActor () -> Void) -> Bool {
        guard watchable else { return false }
        log.append("watch")
        (self.input, self.interrupted, self.tick) = (input, interrupted, tick)
        return true
    }
    func stopWatching() { log.append("stop"); (input, interrupted, tick) = (nil, nil, nil) }
    func cover(_ screen: CoverScreen) -> Bool {
        log.append("cover \(screen.id)")
        covers.append(screen.id)
        return screen.id != failsOn
    }
    func explain(keys: Bool) { explained = keys }
    func removeCovers() { log.append("remove"); covers = [] }
}

@MainActor
private final class Rig {
    let system = FakeScreens()
    var time = ContinuousClock.now
    var saved: [Bool] = []
    var reasons: [ScreenCoverReason?] = []
    let engine: Int32 = 4242
    var temporary: UInt32? = 71
    lazy var cover = ScreenCoverController(system: system, allowed: true, now: { [unowned self] in time },
                                           save: { [unowned self] in saved.append($0) })
    lazy var feature = ScreenCoverFeature(cover: cover, temporary: { [unowned self] in temporary },
                                          virtual: { [60] }, engine: { [unowned self] in engine })

    func dark() { check(darken() == nil && cover.covered == 2 && system.covers == [1, 2], "covers went up") }
    func darken() -> ScreenCoverReason? { cover.darken(display: temporary, virtual: [60], engine: engine) }
    func request(_ dark: Bool) { feature.receive(try! JSONEncoder().encode(ScreenCoverRequest(dark: dark))) }
    func watchedDark() {
        feature.engineOutput(Lines.listen + Lines.connected(1) + Lines.start(3, 1) + Lines.select(3, 71) + Lines.start(3, 71))
        request(true)
        check(cover.covered == 2 && system.covers == [1, 2], "feature covers went up")
        cover.onChange = { [unowned self] in reasons.append($0) }
    }
    func bright(_ why: String, line: Int = #line) {
        check(cover.covered == 0 && system.covers.isEmpty && !system.watching, "\(why) left covers or monitors", line: line)
    }
}

/// Same wording and field order as flux-host after its color codes are removed.
private enum Lines {
    static let listen = "  pixel listen   : 0.0.0.0:9000\n"
    static func connected(_ count: Int) -> String {
        "2026-12-22T11:23:47.020567Z  INFO flux_host: pixel client connected — starting encoder remote=192.0.2.7:64346 viewers=\(count)\n"
    }
    static func start(_ viewer: Int, _ display: Int?) -> String {
        "2026-12-22T11:23:47.488042Z  INFO viewer{id=\(viewer)}: flux_stream::mac: stream: encoder starting (zero-copy NV12) actual_width=1920 actual_height=1240 display_id=\(display.map { "Some(\($0))" } ?? "None") fps=30\n"
    }
    static func select(_ viewer: Int, _ display: Int?) -> String {
        "2026-12-22T11:23:47.648221Z  INFO viewer{id=\(viewer)}: flux_stream::mac: SetActiveDisplay — restarting capture display_id=\(display.map { "Some(\($0))" } ?? "None")\n"
    }
    static func closed(_ viewer: Int) -> String {
        "2026-12-22T11:23:54.570217Z  INFO viewer{id=\(viewer)}: flux_stream::mac: pixel connection closed — ending session\n"
    }
}

private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    guard !condition else { return }
    FileHandle.standardError.write(Data("ScreenCover line \(line): \(message)\n".utf8))
    exit(1)
}

@main @MainActor
private enum ScreenCoverTests {
    static func main() async throws {
        switch CommandLine.arguments.dropFirst().first {
        case "window": child(stalling: false)
        case "stall": child(stalling: true)
        default: break
        }
        order()
        refusals()
        exits()
        pairingEnds()
        cooldown()
        secureInput()
        capturedDisplays()
        followsThePicture()
        viewer()
        realClasses()
        try await processes()
        print("Screen covers passed (opt-in, refusals, every exit, capture log, viewer text, crash and stall)")
    }

    static func order() {
        let rig = Rig()
        rig.dark()
        // A cover must never be up before its way out works.
        check(rig.system.log == ["watch", "cover 1", "cover 2"], "order \(rig.system.log)")
        check(rig.system.explained == true, "text missing")
        check(rig.darken() == nil && rig.system.covers == [1, 2], "a repeated request stacked covers")
    }

    static func refusals() {
        func refused(_ reason: ScreenCoverReason, line: Int = #line, _ change: (Rig) -> Void) {
            let rig = Rig()
            change(rig)
            check(rig.darken() == reason, "expected \(reason)", line: line)
            rig.bright("\(reason)", line: line)
        }
        refused(.notAllowed) { $0.cover.allowed = false }
        refused(.accessibility) { $0.system.canWatchKeys = false }
        refused(.notShowing) { $0.temporary = nil }
        refused(.notShowing) { $0.temporary = 99 }
        refused(.notShowing) { $0.system.mirrored = [71] }
        refused(.noScreens) { $0.system.screens = [FakeScreens.temporary, FakeScreens.own] }
        refused(.failed) { $0.system.watchable = false }
        refused(.failed) {
            $0.system.screens.append(FakeScreens.third)
            $0.system.failsOn = 2 // Second of three. The first must not stay covered.
        }
        let off = Rig()
        off.cover.allowed = false
        off.feature.engineOutput(Lines.start(3, 71))
        off.request(true)
        off.bright("a viewer request without the owner's opt-in")
        check(off.saved == [false], "opt-in was not saved")
    }

    static func exits() {
        let ways: [(String, ScreenCoverReason?, (Rig) -> Void)] = [
            ("hardware key or click", .local, { $0.system.input?(0) }),
            ("input without a source", .local, { $0.system.input?(nil) }),
            ("input from another process", .local, { $0.system.input?(77) }),
            ("menu", .local, { $0.cover.restore(.local) }),
            ("viewer request", nil, { $0.request(false) }),
            ("viewer lost, stream stopped or host quitting", nil, { $0.feature.detached() }),
            ("screen unplugged", .displaysChanged, {
                $0.system.screens.remove(at: 1)
                $0.system.interrupted?(.displaysChanged)
            }),
            ("screen moved without a notification", .displaysChanged, {
                $0.system.screens[1].frame.origin.x += 10
                $0.system.tick?()
            }),
            ("sleep or wake", .sleep, { $0.system.interrupted?(.sleep) }),
            ("lock or user switch", .session, { $0.system.interrupted?(.session) }),
            ("one hour", .timeLimit, { $0.time += .seconds(3600); $0.system.tick?() }),
            ("Accessibility removed", .accessibility, { $0.system.canWatchKeys = false; $0.system.tick?() }),
            ("owner's switch", .turnedOff, { $0.cover.allowed = false }),
            ("viewer picked another display", .picture, { $0.feature.engineOutput(Lines.select(3, 1)) }),
            ("second viewer arrived", .picture, { $0.feature.engineOutput(Lines.connected(2)) }),
            ("streaming engine restarted", .picture, { $0.feature.engineOutput(Lines.listen) }),
        ]
        for (name, reason, act) in ways {
            let rig = Rig()
            rig.watchedDark()
            act(rig)
            rig.bright(name)
            check(rig.reasons == [reason], "\(name) reported \(rig.reasons)")
            rig.cover.restore(.local)
            check(rig.reasons.count == 1, "\(name) restored twice")
        }

        let rig = Rig()
        rig.watchedDark()
        rig.system.input?(Int64(rig.engine))
        rig.system.input?(Int64(ProcessInfo.processInfo.processIdentifier))
        rig.system.interrupted?(.displaysChanged) // Nothing moved.
        rig.time += .seconds(3599)
        rig.system.tick?()
        check(rig.cover.covered == 2 && rig.system.covers == [1, 2], "the viewer's own input removed the covers")
    }

    /// The next pairing starts without this one's permission.
    static func pairingEnds() {
        let rig = Rig()
        rig.dark()
        rig.feature.pairingEnded()
        check(rig.system.covers.isEmpty && !rig.cover.allowed && rig.saved == [false], "consent outlived its pairing")
        check(rig.darken() == .notAllowed, "darkened without a new permission")
    }

    static func cooldown() {
        let rig = Rig()
        rig.dark()
        rig.system.input?(0)
        rig.time += .milliseconds(29_900)
        check(rig.darken() == .wait, "covers came back within 30 seconds")
        rig.bright("cooldown")
        rig.time += .milliseconds(200)
        rig.dark()
        rig.cover.restore(nil) // The viewer's own choice has no waiting time.
        rig.dark()
    }

    static func secureInput() {
        let rig = Rig()
        rig.dark()
        rig.system.keysArrive = false
        rig.system.tick?()
        check(rig.system.explained == false && rig.cover.covered == 2, "text still promises keys")
        rig.system.keysArrive = true
        rig.system.tick?()
        check(rig.system.explained == true, "text did not recover")
        check(CoverWindow.text(keys: true) != CoverWindow.text(keys: false), "same text")
    }

    static func capturedDisplays() {
        var log = CapturedDisplays()
        check(!log.allShow(71), "unknown counted as safe")
        // Pipe reads can end anywhere.
        for character in Lines.listen + Lines.connected(1) + Lines.start(1, 1) { log.read(String(character)) }
        check(log.allShow(1) && !log.allShow(71), "first capture")
        log.read(Lines.select(1, 1))
        check(log.allShow(1), "a repeated choice does not restart capture")
        log.read(Lines.select(1, 71))
        check(!log.allShow(1) && !log.allShow(71), "mid-switch")
        log.read(Lines.start(1, 71))
        check(log.allShow(71), "switched")
        log.read(Lines.connected(2))
        check(!log.allShow(71), "an arriving viewer starts on the main screen")
        log.read(Lines.start(2, 1))
        check(!log.allShow(71), "one viewer elsewhere")
        log.read(Lines.closed(2))
        check(log.allShow(71), "it left")
        log.read(Lines.start(1, nil))
        check(!log.allShow(71), "all displays together")
        log.read(Lines.connected(1) + Lines.start(5, 71))
        check(log.allShow(71), "viewers=1 replaces a session that never said goodbye")
    }

    static func followsThePicture() {
        let rig = Rig()
        rig.request(true)
        rig.bright("a request before the engine named a display")
        rig.feature.engineOutput(Lines.listen + Lines.connected(1) + Lines.start(3, 1))
        rig.request(true)
        rig.bright("a request while the viewer watches the Mac's own screen")
        check(rig.system.log.isEmpty, "a refused request reached the system")
        rig.feature.receive(Data("nonsense".utf8))
        rig.bright("a malformed request")
    }

    static func viewer() {
        let model = ScreenCoverModel()
        var sent: [Bool] = []
        var said: [String] = []
        model.send = { sent.append($0.dark); return true }
        model.say = { said.append($0) }
        func receive(_ state: ScreenCoverState) { model.receive(try! JSONEncoder().encode(state)) }
        receive(.init(allowed: true, ready: true))
        model.setDark(true)
        check(sent == [true] && model.pending && model.confirmed && model.state?.dark == false,
              "the switch moved before the Mac answered")
        receive(.init(allowed: true, ready: true, dark: true, screens: 2))
        check(!model.pending && model.state?.dark == true && said.count == 1, "confirmation")
        receive(.init(allowed: true, ready: true, reason: "local"))
        check(model.state?.dark == false && said.last == ScreenCoverModel.text("local"), "reason")
        receive(.init(allowed: true, ready: true, dark: true, screens: 2))
        model.receive(nil)
        check(model.state == nil && said.count == 4, "a lost link must clear the state and say so")
        model.receive(Data("[]".utf8))
        check(model.state == nil, "malformed state")
        let texts = ScreenCoverReason.allCases.map { ScreenCoverModel.text($0.rawValue) }
        check(texts.allSatisfy { !$0.isEmpty } && !ScreenCoverModel.text("from a newer Mac").isEmpty, "missing text")
    }

    /// Checks the production window and event reading without showing or posting anything.
    static func realClasses() {
        let frame = CGRect(x: 0, y: 0, width: 640, height: 400)
        let window = CoverWindow(frame: frame)
        check(!window.isVisible && window.frame == frame && !window.canBecomeKey && !window.canBecomeMain, "window")
        check(!window.hidesOnDeactivate && !window.ignoresMouseEvents && window.isOpaque
            && window.level.rawValue == Int(CGShieldingWindowLevel()), "window would hide or let clicks through")
        check(window.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]), "Spaces")

        guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else {
            return check(false, "no event")
        }
        key.setIntegerValueField(.eventSourceUnixProcessID, value: 4242)
        let event = NSEvent(cgEvent: key)
        check(event.flatMap(MacScreenCovers.source) == 4242, "the source process was lost")
        func system(_ subtype: Int16) -> Bool? {
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                               context: nil, subtype: subtype, data1: 0, data2: 0).map(MacScreenCovers.isPress)
        }
        check(system(8) == true && system(7) == false && event.map(MacScreenCovers.isPress) == true, "press filter")
    }

    // MARK: Crash and stall

    static func child(stalling: Bool) -> Never {
        NSApplication.shared.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: CGRect(x: 2, y: 2, width: 24, height: 24), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        let watchdog = StallWatchdog { _ in _exit(70) }
        watchdog.start(engine: nil)
        let started = Date()
        while !stalling || started.timeIntervalSinceNow > -1 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            watchdog.beat()
        }
        sleep(30)
        _exit(0)
    }

    static func windows(of pid: Int32) -> Int {
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid }.count
    }

    static func processes() async throws {
        func launch(_ mode: String) async throws -> Process? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [mode]
            try process.run()
            for _ in 0..<50 where windows(of: process.processIdentifier) == 0 { try await Task.sleep(for: .milliseconds(100)) }
            guard windows(of: process.processIdentifier) > 0 else {
                process.terminate()
                print("SKIP \(mode): no window server session")
                return nil
            }
            return process
        }
        if let crashed = try await launch("window") {
            try await Task.sleep(for: .seconds(6))
            check(crashed.isRunning, "the watchdog ended a responsive process")
            kill(crashed.processIdentifier, SIGKILL)
            let killed = ContinuousClock.now
            while windows(of: crashed.processIdentifier) > 0 {
                check(killed.duration(to: .now) < .seconds(1), "a window outlived its process")
                try await Task.sleep(for: .milliseconds(20))
            }
            print("kill -9: 0 windows after \(killed.duration(to: .now))")
        }
        if let stalled = try await launch("stall") {
            let start = ContinuousClock.now
            while stalled.isRunning {
                check(start.duration(to: .now) < .seconds(8), "the watchdog missed a stall")
                try await Task.sleep(for: .milliseconds(50))
            }
            check(stalled.terminationStatus == 70 && windows(of: stalled.processIdentifier) == 0, "stall exit")
            print("stall: ended \(start.duration(to: .now)) after launch, stalled from about 1 s")
        }
    }
}
