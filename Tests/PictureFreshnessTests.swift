import Foundation

/// A synthetic Mac, network and glass around the real state machine. Time
/// moves in the session's 50 ms ticks. Capture times use the Mac's clock.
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

    private(set) var probes = 0
    private(set) var holds: [TimeInterval] = []
    private(set) var lastPresented: TimeInterval = 0
    private var inFlight: [(at: TimeInterval, captured: TimeInterval)] = []
    private var unanswered = 0
    private var lastPing: TimeInterval = 0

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
        for _ in 0..<Int((seconds / 0.05).rounded()) {
            now += 0.05
            if now - lastPing >= 2 { pong() }
            if typing { freshness.input(at: now) }
            while let next = inFlight.first, next.at <= now {
                inFlight.removeFirst()
                if videoAlive {
                    present(captured: next.captured)
                    unanswered = 0
                }
            }
            switch freshness.tick(at: now, rtt: rtt) {
            case .probe:
                probes += 1
                unanswered += 1
                if !lost(unanswered) { inFlight.append((now + rtt + 0.03, now + rtt / 2)) }
            case .hold: holds.append(now)
            case nil: break
            }
        }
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
                precondition(bench.holds.isEmpty && bench.freshness.acceptsInput, "False hold: \(name)")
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
        bench.advance(30)
        precondition(bench.freshness.canResume && bench.holds.count == 1)
        // It froze again behind the Resume button.
        bench.videoAlive = false
        bench.advance(7)
        precondition(!bench.freshness.canResume && !bench.freshness.resume(at: bench.now))
        bench.videoAlive = true
        bench.advance(3)
        precondition(bench.freshness.resume(at: bench.now) && bench.freshness.acceptsInput)
        bench.advance(60)
        precondition(bench.holds.count == 1)
        print("Resume needs a frame presented after the hold and a tap")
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
        precondition(bench.probes == requests && bench.holds.isEmpty && !bench.freshness.acceptsInput)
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
        precondition(bench.freshness.resume(at: bench.now) && bench.freshness.acceptsInput)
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
        // Fragments that never add up to a frame still end in a hold.
        while now < 5 { now += 0.05; _ = freshness.tick(at: now, rtt: 0.05, arriving: true) }
        precondition(freshness.isHeld)
        print("A slow answer gets time, an endless one does not")
    }
}
