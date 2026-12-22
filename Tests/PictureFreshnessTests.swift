import Foundation

/// A synthetic Mac, network and glass around the real state machine. Frames
/// land in 5 ms steps, and the session looks every 50 ms. Capture times use the
/// Mac's clock. "Current" means that encoder and path are current. Whether the
/// Mac still captures its display cannot be told apart here or in the app.
private struct Bench {
    static let clockGap: TimeInterval = 81_234.5
    var freshness = PictureFreshness()
    var clock = HostClock()
    var now: TimeInterval = 1_000
    var rtt: TimeInterval = 0.02
    var videoAlive = true
    /// Drop this request, by its number since the last answer.
    var lost: (Int) -> Bool = { _ in false }
    var typing = false
    /// A button or key stays down without moving.
    var holding = false
    /// Fragments of an answer keep coming and never complete a frame.
    var partial = false

    private(set) var probes = 0
    private(set) var holds: [TimeInterval] = []
    private(set) var lastPresented: TimeInterval = 0
    private var inFlight: [(at: TimeInterval, captured: TimeInterval)] = []
    private var unanswered = 0
    private var lastPing: TimeInterval = 0
    private var step = 0

    init(rtt: TimeInterval = 0.02, hostClock: Bool = true) {
        self.rtt = rtt
        sendsClock = hostClock
        pong()
        freshness.begin(at: now)
        present(captured: now)
    }
    private let sendsClock: Bool

    private mutating func pong() {
        lastPing = now
        guard sendsClock else { return }
        clock.pong(hostUs: hostUs(now - rtt / 2), sent: now - rtt, received: now)
    }

    func hostUs(_ local: TimeInterval) -> UInt64 { UInt64((local + Self.clockGap) * 1_000_000) }

    @discardableResult
    mutating func present(captured: TimeInterval) -> Bool {
        lastPresented = now
        return freshness.presented(captureUs: hostUs(captured), at: now, clock: clock, rtt: rtt)
    }

    /// Control traffic keeps flowing whatever happens to the video.
    mutating func advance(_ seconds: TimeInterval) {
        for _ in 0..<Int((seconds / 0.005).rounded()) {
            now += 0.005
            step += 1
            while let next = inFlight.first, next.at <= now {
                inFlight.removeFirst()
                if videoAlive {
                    present(captured: next.captured)
                    unanswered = 0
                }
            }
            guard step.isMultiple(of: 10) else { continue }
            if now - lastPing >= 2 { pong() }
            if typing { use() }
            if freshness.isHeld { everHeld = true }
            let arriving = partial && freshness.firstProbe.map { now - $0 > rtt } ?? false
            switch freshness.tick(at: now, rtt: rtt, arriving: arriving, holding: holding) {
            case .probe: ask()
            case .hold: holds.append(now)
            case nil: break
            }
        }
    }
    private(set) var everHeld = false

    /// 30 ms to encode, decode and reach the glass, plus the round trip.
    private mutating func ask() {
        probes += 1
        unanswered += 1
        if !lost(unanswered) { inFlight.append((now + rtt + 0.03, now + rtt / 2)) }
    }

    /// What the session does when a finger, pointer or key goes down.
    mutating func use() {
        if freshness.input(at: now) == .probe { ask() }
    }

    /// The gate's answer for an action now.
    mutating func act() -> Bool {
        use()
        return freshness.acceptsInput
    }

    mutating func tapResume() -> Bool {
        let probing = freshness.firstProbe
        let asked = freshness.resume(at: now)
        if asked, freshness.firstProbe != probing { ask() }
        return asked
    }

    /// How long after the last presentation an action still got through.
    mutating func acceptedFor() -> TimeInterval {
        let last = freshness.lastProof
        var latest = last
        for _ in 0..<2_000 {
            advance(0.005)
            if freshness.lastProof == last, act() { latest = now }
        }
        return latest - last
    }
}

@main
private enum PictureFreshnessTests {
    static func main() {
        stallsWhileWorking()
        stallsWhileReading()
        stillDesktop()
        resumeNeedsPictureAndTap()
        lateAndOldFrames()
        clocks()
        awayAndBack()
        slowLink()
        oldProofs()
        deadPictureAtEveryRoundTrip()
        firstTaps()
        heldStill()
        coveredAndReturned()
        gate()
        print("PictureFreshness checks passed")
    }

    static func stallsWhileWorking() {
        var slowest = 0.0
        for index in 0..<20 {
            var bench = Bench(rtt: 0.005 * Double(index % 20 + 1))
            bench.typing = true
            for _ in 0..<(20 + index) { bench.advance(0.05); bench.present(captured: bench.now - 0.02) }
            precondition(bench.freshness.acceptsInput && bench.holds.isEmpty)
            bench.videoAlive = false
            let last = bench.lastPresented
            bench.advance(3)
            precondition(bench.holds.count == 1 && !bench.freshness.acceptsInput)
            slowest = max(slowest, bench.holds[0] - last)
        }
        precondition(slowest <= 1.0001, "Working stall marked after \(slowest) s")
        print(String(format: "20 of 20 stalls with input marked, slowest %.2f s after the last proof", slowest))
    }

    static func stallsWhileReading() {
        var slowest = 0.0, resting = 0.0, firstTouch = 0.0
        for index in 0..<20 {
            var bench = Bench(rtt: 0.005 * Double(index + 1))
            bench.advance(1 + Double(index) * 0.35)
            bench.videoAlive = false
            let last = bench.lastPresented
            bench.advance(3)
            precondition(bench.holds.count == 1)
            slowest = max(slowest, bench.holds[0] - last)

            var parked = Bench(rtt: 0.05)
            parked.advance(60 + Double(index) * 0.35)
            parked.videoAlive = false
            let parkedLast = parked.lastPresented
            var touched = parked
            parked.advance(8)
            precondition(parked.holds.count == 1)
            resting = max(resting, parked.holds[0] - parkedLast)

            // The first touch checks at once instead of waiting out the pause.
            touched.advance(0.5)
            guard touched.holds.isEmpty else { continue }
            let touch = touched.now
            touched.freshness.input(at: touch)
            touched.advance(1.2)
            precondition(touched.holds.count == 1)
            firstTouch = max(firstTouch, touched.holds[0] - touch)
        }
        precondition(slowest <= 3, "Idle stall marked after \(slowest) s")
        precondition(resting <= 6, "Resting stall marked after \(resting) s")
        precondition(firstTouch <= 1, "First touch on a stale picture was allowed for \(firstTouch) s")
        print(String(format: "20 of 20 idle stalls marked within %.2f s, resting %.2f s, first touch %.2f s",
                     slowest, resting, firstTouch))
    }

    static func stillDesktop() {
        for (name, lost) in [("every request answered", { _ in false }),
                             ("every first request lost", { $0 == 1 })] as [(String, (Int) -> Bool)] {
            for typing in [false, true] {
                var bench = Bench(rtt: 0.05)
                bench.lost = lost
                bench.typing = typing
                bench.advance(30 * 60)
                precondition(bench.holds.isEmpty && bench.freshness.isOpen, "False hold: \(name)")
                print("30 simulated minutes of a still desktop, \(name)\(typing ? ", constant input" : ""): "
                      + "0 holds, \(bench.probes) requests")
            }
        }
        // Alternate which first requests are lost.
        var bench = Bench(rtt: 0.05)
        for round in 0..<360 {
            bench.lost = { $0 == 1 && round.isMultiple(of: 2) }
            bench.advance(5)
        }
        precondition(bench.holds.isEmpty)
    }

    static func resumeNeedsPictureAndTap() {
        var bench = Bench()
        bench.typing = true
        bench.advance(0.2)
        bench.videoAlive = false
        bench.advance(20)
        precondition(bench.holds.count == 1 && bench.freshness.isHeld)
        precondition(!bench.freshness.canResume && !bench.freshness.resume(at: bench.now), "Resumed without a picture")
        // A frame from before the hold does not count, even if it is reported late.
        let early = bench.freshness.presented(captureUs: bench.hostUs(bench.holds[0] - 0.01), at: bench.holds[0] - 0.005,
                                              clock: bench.clock, rtt: bench.rtt)
        precondition(!early && !bench.freshness.canResume)
        bench.videoAlive = true
        bench.advance(3)
        precondition(bench.freshness.canResume && !bench.freshness.acceptsInput, "The picture alone resumed input")
        bench.typing = false
        // The offer stays true for as long as it is shown.
        for _ in 0..<600 {
            bench.advance(0.05)
            precondition(bench.freshness.canResume && bench.holds.count == 1, "The Resume offer came and went")
            precondition(bench.now - bench.freshness.lastProof <= PictureFreshness.acceptedAge)
        }
        // It froze again behind the Resume button.
        bench.videoAlive = false
        bench.advance(1.55)
        precondition(!bench.freshness.canResume && !bench.tapResume(), "Resume was offered on an old picture")
        bench.videoAlive = true
        bench.advance(3)
        // It freezes in the moment of the tap. The hold stays.
        bench.videoAlive = false
        precondition(bench.tapResume() && bench.freshness.isResuming && !bench.freshness.acceptsInput)
        precondition(!bench.tapResume(), "A second tap asked twice")
        bench.advance(PictureFreshness.acceptedAge + 0.1)
        precondition(bench.freshness.isHeld && !bench.freshness.isResuming && !bench.freshness.canResume)
        // The next current picture offers it again, and that tap works.
        bench.videoAlive = true
        bench.advance(2)
        precondition(bench.freshness.canResume && bench.freshness.isHeld, "Resumed by itself after a failed tap")
        precondition(bench.tapResume() && !bench.freshness.acceptsInput, "Resumed on a picture from before the tap")
        let tapped = bench.now
        while bench.freshness.isHeld { bench.advance(0.005); precondition(bench.now - tapped < 0.2) }
        precondition(bench.freshness.lastProof > tapped && bench.freshness.acceptsInput)
        bench.advance(60)
        precondition(bench.holds.count == 1)
        print("Resume needs a tap and a frame presented after that tap")
    }

    static func lateAndOldFrames() {
        var bench = Bench(rtt: 0.05)
        bench.typing = true
        bench.advance(0.2)
        bench.videoAlive = false
        // A queue drains: every frame is newer than the last, all are old.
        for step in 0..<40 {
            bench.advance(0.05)
            let proof = bench.present(captured: bench.now - 1.5 - Double(40 - step) * 0.01)
            precondition(!proof, "A queued frame counted as proof")
        }
        precondition(bench.holds.count == 1)
        // Repeats of one capture prove nothing.
        let time = bench.now
        precondition(bench.present(captured: time - 0.02))
        precondition(!bench.present(captured: time - 0.02))
        // The limit grows with the round trip.
        var slow = Bench(rtt: 0.5)
        slow.freshness.begin(at: slow.now)
        precondition(!slow.present(captured: slow.now - 1.6) && slow.present(captured: slow.now - 1.4))
        print("Queued, late and repeated frames are not proof")
    }

    static func clocks() {
        // An older Mac sends no clock.
        var older = Bench(hostClock: false)
        older.advance(120)
        precondition(older.holds.isEmpty && older.clock.offset == nil)
        precondition(!older.present(captured: older.now - 1.5), "Queueing was missed without the Mac's clock")
        older.videoAlive = false
        older.advance(8)
        precondition(older.holds.count == 1)

        // "All displays" stamps frames from the start of its own capture.
        var bench = Bench()
        bench.freshness.begin(at: bench.now)
        func sinceStart(_ local: TimeInterval) -> UInt64 { UInt64((local - 990) * 1_000_000) }
        for _ in 0..<200 {
            bench.now += 0.05
            let proof = bench.freshness.presented(captureUs: sinceStart(bench.now - 0.03), at: bench.now,
                                                  clock: bench.clock, rtt: bench.rtt)
            precondition(proof, "A composite of all displays was mistaken for a stale one")
            precondition(bench.freshness.tick(at: bench.now, rtt: bench.rtt) == nil)
        }
        precondition(!bench.freshness.presented(captureUs: sinceStart(bench.now - 1.4), at: bench.now + 0.1,
                                                clock: bench.clock, rtt: bench.rtt))

        // The best sample wins, and a clock that stopped replaces the old ones.
        var clock = HostClock()
        clock.pong(hostUs: 100_000_000, sent: 10, received: 10.4)
        clock.pong(hostUs: 102_000_000, sent: 12.19, received: 12.21)
        precondition(abs(clock.offset! + 89.8) < 0.0001)
        clock.pong(hostUs: 103_000_000, sent: 23.19, received: 23.21)
        precondition(abs(clock.offset! + 79.8) < 0.0001)
        clock.pong(hostUs: 1, sent: 5, received: 4)
        precondition(abs(clock.offset! + 79.8) < 0.0001)
        print("Mac clock, no clock and the all-displays clock are told apart")
    }

    static func awayAndBack() {
        var bench = Bench()
        bench.advance(1)
        bench.freshness.suspend()
        let requests = bench.probes
        bench.advance(600)
        precondition(bench.probes == requests && bench.holds.isEmpty && !bench.act() && bench.probes == requests)
        // Back: blocked until a picture was shown, without a Resume prompt.
        bench.freshness.begin(at: bench.now, probeNow: true)
        precondition(!bench.freshness.acceptsInput)
        bench.advance(0.2)
        precondition(bench.freshness.acceptsInput && bench.probes == requests + 1 && bench.holds.isEmpty)
        // Back, but nothing comes. Say so instead of ignoring touches for ever.
        bench.freshness.suspend()
        bench.videoAlive = false
        bench.freshness.begin(at: bench.now, probeNow: true)
        let back = bench.now
        bench.advance(5)
        precondition(bench.holds.count == 1 && (2.9...3.3).contains(bench.holds[0] - back), "\(bench.holds) \(back)")
        // The hold outlives a lost connection and still needs a tap.
        bench.freshness.suspend()
        precondition(bench.freshness.isHeld && !bench.freshness.canResume)
        bench.videoAlive = true
        bench.freshness.begin(at: bench.now)
        bench.advance(1)
        precondition(!bench.freshness.acceptsInput && bench.freshness.canResume)
        precondition(bench.tapResume())
        bench.advance(0.1)
        precondition(bench.freshness.acceptsInput)
        print("Background, return and reconnect keep their own rules")
    }

    static func slowLink() {
        // A keyframe that takes 1.5 s to arrive is not a freeze while it is arriving.
        var freshness = PictureFreshness()
        let clock = HostClock()
        freshness.begin(at: 0)
        precondition(freshness.presented(captureUs: 1, at: 0.01, clock: clock, rtt: 0.05))
        freshness.input(at: 0.1)
        var now = 0.1, probe: TimeInterval?
        while now < 1.8 {
            now += 0.05
            let arriving = probe.map { now > $0 + 0.1 } ?? false
            if freshness.tick(at: now, rtt: 0.05, arriving: arriving) == .probe { probe = probe ?? now }
            precondition(!freshness.isHeld)
        }
        precondition(!freshness.acceptsInput, "A slow answer kept an old picture usable")
        // Fragments that never add up to a frame still end in a hold.
        while now < 5 { now += 0.05; _ = freshness.tick(at: now, rtt: 0.05, arriving: true) }
        precondition(freshness.isHeld)

        // An answer slower than the accepted age: refused meanwhile, no hold, then open again.
        var bench = Bench(rtt: 0.05)
        bench.advance(3)
        bench.videoAlive = false
        bench.partial = true
        bench.advance(2)
        precondition(!bench.act() && bench.holds.isEmpty, "An answer still arriving was called a freeze")
        bench.present(captured: bench.now - 0.9)
        precondition(bench.act())
        // The same fragments without an end.
        let last = bench.now
        bench.advance(6)
        precondition(bench.holds.count == 1 && bench.holds[0] - last < 5 && !bench.act())
        print("A slow answer gets time, an endless one does not, and neither lets old pictures take input")
    }

    /// The auditor's two cases, step by step.
    static func oldProofs() {
        let clock = HostClock()
        var idle = PictureFreshness()
        idle.begin(at: 0)
        for tick in 20...300 {
            let time = Double(tick) / 20
            if tick % 20 == 0 { idle.presented(captureUs: UInt64(tick * 50_000), at: time, clock: clock, rtt: 0.02) }
            _ = idle.tick(at: time, rtt: 0.02)
        }
        precondition(idle.acceptsInput)
        for tick in 301...380 { _ = idle.tick(at: Double(tick) / 20, rtt: 0.02) }
        precondition(!idle.acceptsInput, "An action 4 s after the last picture was accepted")

        var hold = PictureFreshness()
        hold.begin(at: 0)
        hold.presented(captureUs: 1_000_000, at: 1, clock: clock, rtt: 0.02)
        hold.input(at: 1.01)
        for tick in 21...50 { _ = hold.tick(at: Double(tick) / 20, rtt: 0.02) }
        precondition(hold.isHeld)
        hold.presented(captureUs: 3_000_000, at: 3, clock: clock, rtt: 0.02)
        precondition(hold.canResume)
        for tick in 61...100 { _ = hold.tick(at: Double(tick) / 20, rtt: 0.02) }
        precondition(!hold.resume(at: 5) && !hold.acceptsInput && hold.isHeld, "Resumed on a picture from 2 s ago")

        // Even without a single tick in between.
        var late = PictureFreshness()
        late.begin(at: 0)
        late.presented(captureUs: 1_000_000, at: 1, clock: clock, rtt: 0.02)
        precondition(late.input(at: 2.6) == .probe && !late.acceptsInput, "The first action did not ask at once")
        late.presented(captureUs: 2_650_000, at: 2.65, clock: clock, rtt: 0.02)
        precondition(late.input(at: 2.7) == nil && late.acceptsInput)
        print("An old proof opens neither the gate nor a hold")
    }

    static func deadPictureAtEveryRoundTrip() {
        var report: [String] = []
        for rtt in [0.005, 0.05, 0.1, 0.15, 0.3, 0.6, 1, 1.9] {
            var slowest = 0.0
            for offset in 0..<20 {
                var bench = Bench(rtt: rtt)
                bench.typing = true
                bench.advance(3 + Double(offset) * 0.045)
                bench.videoAlive = false
                slowest = max(slowest, bench.acceptedFor())
                precondition(bench.holds.count == 1 && !bench.freshness.acceptsInput)
            }
            precondition(slowest <= PictureFreshness.acceptedAge + 0.0001, "\(rtt) s RTT accepted input for \(slowest) s")
            report.append(String(format: "%.0f ms %.2f s", rtt * 1000, slowest))
        }
        // One Pong was held up just before the path died.
        var bench = Bench(rtt: 0.05)
        bench.typing = true
        bench.advance(3)
        bench.rtt = 1.9
        bench.videoAlive = false
        precondition(bench.acceptedFor() <= PictureFreshness.acceptedAge + 0.0001, "A slow Pong stretched the limit")
        // Nor does a round trip make an old frame current.
        var old = Bench(rtt: 1.9)
        old.freshness.begin(at: old.now)
        precondition(!old.present(captured: old.now - 1.6))
        print("Input on a dead picture ended after: " + report.joined(separator: ", "))
    }

    /// Taps in a healthy session on a still desktop that sends nothing by itself.
    static func firstTaps() {
        for rtt in [0.005, 0.05, 0.15] {
            // Down, then recognized 60 to 140 ms later.
            func tap(_ bench: inout Bench, _ index: Int) -> Bool {
                bench.use()
                bench.advance(0.06 + Double(index * 7 % 17) * 0.005)
                return bench.act()
            }
            var bench = Bench(rtt: rtt)
            var reading = 0, rested = 0, keys = 0
            for index in 0..<200 {
                bench.advance(2 + Double(index * 13 % 80) * 0.1) // Every 2 to 10 s
                if !tap(&bench, index) { reading += 1 }
            }
            for index in 0..<200 {
                bench.advance(40 + Double(index * 13 % 200) * 0.05)
                if !tap(&bench, index) { rested += 1 }
                bench.advance(0.5)
                precondition(tap(&bench, index), "The second try was refused too")
            }
            for index in 0..<200 {
                bench.advance(40 + Double(index * 13 % 200) * 0.05)
                if !bench.act() { keys += 1 }
            }
            precondition(bench.holds.isEmpty)
            precondition(reading == 0, "\(reading) taps lost while reading at \(rtt) s")
            if rtt < 0.01 { precondition(rested == 0, "\(rested) first taps lost") }
            print(String(format: "%.0f ms RTT: discarded %d of 200 taps every 2 to 10 s, %d of 200 first taps and "
                         + "%d of 200 first keys after 40 to 50 s of rest", rtt * 1000, reading, rested, keys))
        }
    }

    static func heldStill() {
        var bench = Bench(rtt: 0.05)
        bench.advance(1)
        bench.use()
        bench.holding = true
        for _ in 0..<(120 * 20) {
            bench.advance(0.05)
            precondition(bench.freshness.acceptsInput, "Checking relaxed while a button was held")
        }
        bench.videoAlive = false
        let last = bench.lastPresented
        bench.advance(3)
        precondition(bench.holds.count == 1 && bench.holds[0] - last <= 1.85, "\(bench.holds) \(last)")
        print(String(format: "A button held still for 2 minutes is dropped %.2f s after the last picture",
                     bench.holds[0] - last))
    }

    static func coveredAndReturned() {
        var bench = Bench()
        bench.advance(2)
        // Shown again. What was decoded meanwhile was never seen.
        bench.freshness.uncovered(at: bench.now)
        precondition(!bench.freshness.isOpen && !bench.freshness.acceptsInput)
        precondition(!bench.present(captured: bench.now - 5), "A frame from under the cover counted")
        bench.advance(0.15)
        precondition(bench.freshness.acceptsInput && !bench.everHeld)
        // A callback from before the return.
        bench.freshness.suspend()
        bench.advance(60)
        bench.freshness.begin(at: bench.now, probeNow: true)
        precondition(!bench.freshness.presented(captureUs: bench.hostUs(bench.now - 60), at: bench.now - 60,
                                                clock: HostClock(), rtt: 0.02), "A presentation from before the return counted")
        precondition(!bench.freshness.isOpen)
        print("Uncovering and returning start without proof")
    }

    /// One refused part refuses the rest. Releases always pass.
    static func gate() {
        var gate = InputGate()
        func key(_ name: String, _ pressed: Bool) -> ControlMessage { .keyEvent(key: name, modifiers: 0, pressed: pressed) }
        func button(_ pressed: Bool) -> ControlMessage { .mouseButton(button: 0, pressed: pressed) }
        func scroll(_ phase: TrackpadPhase) -> ControlMessage { .trackpadScroll(dx: 0, dy: 1, phase: phase, vx: 9, vy: 9) }
        func pen(_ phase: UInt8, _ id: UInt64 = 7) -> StylusSampleData {
            StylusSampleData(strokeId: id, seq: 1, phase: phase, x: 1, y: 1, pressure: 1, tiltX: 0, tiltY: 0,
                             predicted: false, timestampUs: 1)
        }
        let move = ControlMessage.mouseMove(x: 1, y: 1, absolute: true)
        // The picture is checked between the move and the press of one tap.
        precondition(!gate.admits(move, open: false, at: 1) && !gate.admits(button(true), open: true, at: 1),
                     "Clicked where the pointer is not")
        precondition(gate.admits(button(false), open: false, at: 1))
        precondition(gate.admits(move, open: true, at: 1) && gate.admits(button(true), open: true, at: 1))
        // W without its Command.
        precondition(!gate.admits(key("Meta", true), open: false, at: 2) && !gate.admits(key("w", true), open: true, at: 2.1))
        precondition(gate.admits(key("w", false), open: true, at: 2.2) && gate.admits(key("Meta", false), open: false, at: 2.3))
        precondition(gate.admits(key("w", true), open: true, at: 2.4) && gate.admits(key("w", false), open: false, at: 2.5))
        // A window that lost focus never reports the release.
        precondition(!gate.admits(key("Meta", true), open: false, at: 3) && gate.admits(key("a", true), open: true, at: 7))
        precondition(gate.admits(key("a", false), open: true, at: 7))
        // Middles and ends of gestures that never started.
        precondition(!gate.admits(scroll(.began), open: false, at: 8) && !gate.admits(scroll(.changed), open: true, at: 8)
                     && !gate.admits(scroll(.ended), open: true, at: 8))
        precondition(!gate.admits(pen(1), open: false, at: 8) && !gate.admits(pen(2), open: true, at: 8)
                     && !gate.admits(pen(3), open: true, at: 8))
        precondition(!gate.admits(.trackpadGesture(kind: .smartMagnify, phase: .ended, delta: 0, velocity: 0), open: false, at: 8),
                     "A new smart zoom passed as a release")
        func zoom(_ open: Bool, _ time: TimeInterval) -> Bool {
            gate.admits(.trackpadGesture(kind: .smartMagnify, phase: .ended, delta: 0, velocity: 0), open: open, at: time)
        }
        precondition(!zoom(true, 8.03) && !zoom(true, 8.09), "The repeat of a refused smart zoom got through")
        precondition(zoom(true, 8.5) && zoom(true, 8.53))
        // Everything down when the picture freezes is over, and owed to the Mac.
        precondition(gate.admits(scroll(.began), open: true, at: 9) && gate.admits(pen(1), open: true, at: 9))
        precondition(gate.admits(pen(1, 8), open: true, at: 9) && gate.admits(pen(3, 8), open: true, at: 9.5))
        gate.freeze(at: 10)
        precondition(gate.down.isEmpty && gate.owed == [.button(0), .scroll, .stroke(7), .stroke(8), .key("a")], "\(gate.owed)")
        precondition(gate.admits(scroll(.cancelled), open: false, at: 10) && gate.admits(pen(4), open: false, at: 10)
                     && gate.admits(button(false), open: false, at: 10))
        precondition(!gate.admits(pen(2), open: true, at: 11) && !gate.admits(scroll(.changed), open: true, at: 11),
                     "The old gesture went on after Resume")
        precondition(gate.admits(pen(1, 9), open: true, at: 12) && gate.admits(pen(2, 9), open: true, at: 12))
        gate.settle()
        precondition(gate.owed.isEmpty && gate.down == [.stroke(9)])
        print("A refused start refuses the rest, releases always pass")
    }
}
