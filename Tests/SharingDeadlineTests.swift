import Foundation

/// Fake continuous clock and a defaults suite of its own. No real sleep, wall
/// clock, password prompt or stream is involved.
final class FakeTime: @unchecked Sendable {
    var now: UInt64 = 5_000_000_000
    func advance(_ seconds: Double) { now += UInt64(seconds * 1e9) }
    func clock(boot: String = "boot-1") -> SharingClock { SharingClock(nanoseconds: { self.now }, boot: boot) }
}

@main @MainActor
struct SharingDeadlineTests {
    static let suite = "fastport-deadline-\(UUID().uuidString)"
    static let time = FakeTime()
    static var allow = true
    static var asked = 0
    static var stops = 0

    static func period(boot: String = "boot-1") -> SharingPeriod {
        let period = SharingPeriod(clock: time.clock(boot: boot), defaults: UserDefaults(suiteName: suite)!) {
            asked += 1
            return allow
        }
        period.onExpire = { [unowned period] in
            stops += 1
            period.end() // What HostManager does by switching Stream off.
        }
        return period
    }

    static func near(_ value: TimeInterval?, _ expected: TimeInterval) -> Bool {
        value.map { abs($0 - expected) < 0.001 } ?? false
    }

    static func main() async throws {
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Default: no limit, nothing saved, nothing expires.
        var sut = period()
        precondition(sut.limit == 0 && !sut.hasPassed)
        sut.begin(resuming: false)
        time.advance(100_000)
        sut.tick()
        precondition(stops == 0 && sut.remaining == nil && defaults.data(forKey: SharingDeadline.key) == nil)
        sut.end()

        // Remembered. A start is a full period, saved at once.
        await sut.choose(30)
        await sut.choose(31)
        precondition(sut.limit == 30 && asked == 0)
        sut.begin(resuming: false)
        precondition(near(sut.remaining, 1800) && defaults.data(forKey: SharingDeadline.key) != nil)
        precondition(abs(sut.endsAt!.timeIntervalSinceNow - 1800) < 2)
        time.advance(1799.5)
        sut.tick()
        precondition(stops == 0)
        time.advance(0.5)
        sut.tick()
        precondition(stops == 1 && sut.endedAt != nil && sut.endsAt == nil)
        sut.tick()
        precondition(stops == 1, "ended twice")

        // An automatic start after that stays off. The owner's own is new.
        precondition(sut.hasPassed && period().hasPassed && period().limit == 30)
        sut.begin(resuming: false)
        precondition(!sut.hasPassed && near(sut.remaining, 1800) && sut.endedAt == nil)

        // Relaunch in the middle, with sleep, which this clock counts.
        time.advance(600)
        var relaunched = period()
        precondition(!relaunched.hasPassed)
        relaunched.begin(resuming: true)
        precondition(near(relaunched.remaining, 1200), "resuming moved the end")
        time.advance(8 * 3600)
        relaunched.tick() // didWakeNotification calls this.
        precondition(stops == 2)

        // A restart of the Mac resets the clock. Unknown means passed.
        sut = period()
        sut.begin(resuming: false)
        precondition(period(boot: "boot-2").hasPassed && period(boot: "").hasPassed && !period().hasPassed)
        // Switching off by hand forgets it.
        sut.end()
        precondition(defaults.data(forKey: SharingDeadline.key) == nil && !period().hasPassed)

        // Longer needs the owner. Shorter doesn't.
        relaunched = period()
        relaunched.begin(resuming: false)
        allow = false
        await relaunched.extend()
        precondition(asked == 1 && near(relaunched.remaining, 1800) && relaunched.notice != nil)
        await relaunched.choose(120)
        await relaunched.choose(0)
        precondition(asked == 3 && near(relaunched.remaining, 1800) && relaunched.limit == 30, "extended without the owner")
        allow = true
        await relaunched.extend()
        precondition(near(relaunched.remaining, 3600) && relaunched.notice == nil && period().limit == 30)
        await relaunched.choose(120)
        precondition(asked == 5 && near(relaunched.remaining, 7200))
        await relaunched.choose(60)
        precondition(asked == 5 && near(relaunched.remaining, 3600) && relaunched.limit == 60)
        await relaunched.choose(0)
        precondition(asked == 6 && relaunched.remaining == nil)
        await relaunched.choose(30)
        precondition(asked == 6 && near(relaunched.remaining, 1800), "adding a limit only shortens")
        // The password arrives after the end. Too late.
        var sent: [TimeInterval?] = []
        relaunched.onChange = { sent.append($0) }
        let slow = SharingPeriod(clock: time.clock(), defaults: defaults) { time.advance(1801); return true }
        slow.onExpire = { stops += 1; slow.end() }
        slow.begin(resuming: true)
        await slow.extend()
        slow.tick()
        precondition(stops == 3 && slow.hasPassed)

        // Real seconds: ends on its own, within a second, and tells the viewer
        // just before.
        let real = SharingPeriod(clock: .system, defaults: defaults) { true }
        await real.choose(30)
        var order: [String] = []
        real.announceEnd = { order.append("announce"); return true }
        real.onExpire = { order.append("stop"); real.end() }
        let short = SharingDeadline(after: 1.2, clock: .system)
        defaults.set(try JSONEncoder().encode(short), forKey: SharingDeadline.key)
        let live = SharingPeriod(clock: .system, defaults: defaults) { true }
        live.announceEnd = real.announceEnd
        live.onExpire = { order.append("stop"); live.end() }
        let start = ContinuousClock.now
        live.begin(resuming: true)
        while order.count < 2, start.duration(to: .now) < .seconds(5) { try await Task.sleep(for: .milliseconds(10)) }
        let took = start.duration(to: .now)
        precondition(order == ["announce", "stop"] && took >= .milliseconds(1200) && took < .milliseconds(2200), "\(took)")
        precondition(!SharingClock.system.boot.isEmpty)

        // The viewer's warnings: each once, again after an extension.
        var warnings = SharingWarnings()
        precondition(warnings.due(1800) == nil && SharingWarnings.next(1800) == 1500)
        precondition(warnings.due(300) == 300 && warnings.due(299) == nil && SharingWarnings.next(300) == 240)
        precondition(warnings.due(60) == 60 && warnings.due(10) == nil && SharingWarnings.next(60) == nil)
        precondition(warnings.due(1860) == nil && warnings.due(300) == 300)
        warnings = SharingWarnings()
        precondition(warnings.due(45) == 60 && warnings.due(44) == nil, "a late attach gets one warning")
        // Values from the network.
        for (value, expected) in [(-1, nil), (0, 0), (90_000, 90), (86_400_001, nil)] as [(Int, TimeInterval?)] {
            precondition(SharingEndMessage(remainingMs: value).remaining == expected)
        }
        print("Sharing deadline passed (relaunch, sleep, reboot, owner checks, end after \(took))")
    }
}
